# haskoin-indexer: proposed architecture

This document proposes the design of an indexer that answers every question
`haskoin-wallet` asks its server, with no database.

## Summary

- The indexer keeps **no copy of the chain**. Bitcoin Core's block files
  (`blk*.dat`) and undo files (`rev*.dat`) stay the only place where
  transactions are stored. The indexer adds about 144 GB of files that say
  where things are, a third of them the id of each transaction.
- The indexer has **no database, no write-ahead log and no undo log of
  blocks**: a reorganisation changes only memory. It has a few large files
  that are written once, one flat file that is updated in place, a small
  journal while a fold writes, and the last blocks in memory.
- The **first build** reads every block once, in parallel on all cores, and
  never writes at a random place. On mainnet it took about 8 minutes
  on the machine it is developed on (24 cores, 60 GB of memory, NVMe),
  and 12 minutes when it may use 4 cores and 8 GB only ("Expected cost of
  the first build"). The indexer is not made for that machine (principle 7).
- A **question of the wallet** costs a fixed, small number of disk reads:
  2 for the balance of an address, about 10 for a full transaction.
- The indexer serves **the same HTTP routes and the same JSON as
  haskoin-store**, for the 11 routes that `hw` uses. So `hw` works without a
  change: the user gives it the address of the indexer. A comparison with
  a real haskoin-store gave the same bytes for 51,188 of 56,035 requests,
  and decision 4 lists the causes of the others. The program follows the
  node's best block and its mempool through the node's ZeroMQ channel
  `sequence` and its RPC, and publishes through the RPC: `hw` syncs and
  publishes with it, with no proxy.
- The price is a **dependency on a Bitcoin Core node on the same machine**,
  or on Bitcoin Cash a node of Bitcoin Cash Node, not pruned, and on the
  format of its undo files, which is internal to the program. By default
  the indexer runs that node itself: it finds or downloads `bitcoind`,
  starts it, waits for the chain, and stops it ("The node that the
  indexer runs").

The counts of this document are those of Bitcoin mainnet at height 978,160,
in November 2026, as the scan of step 1 of the build order measured them:
978,161 blocks, 1.49 billion transactions, 3.58 billion inputs, 4.04 billion
outputs, 787 GB of block files and 110 GB of undo files. Witness data is 285
GB of the block files, and 63% of the transactions have some. The sizes of
the files of the indexer follow from these counts, except the address
file, whose size is still my estimate.

The formats of Bitcoin Core's block files, undo files and `xor.dat` are
checked against files that a Bitcoin Core 32.1 node wrote on regtest.
`test/data/regtest/README.md` says what the check proves. Those of
Bitcoin Cash Node 29.2.0 are checked in the same way
(`test/data/bch-regtest/README.md`): the same formats, with no mask, with
tokens and scripts of 32-byte hashes in the undo data, and with the magic
bytes of Bitcoin in the files of mainnet.

## What the wallet asks

`hw` asks its server 11 questions (`Store` in
`haskoin-wallet/src/Haskoin/Wallet/Store.hs`). Each is one route of
haskoin-store.

| Question of `hw` | Route | What the indexer needs |
|---|---|---|
| `storeHealth` | `GET /health` | The node, by RPC |
| `storeBestBlock` | `GET /block/best` | The table of blocks |
| `storeBlocksAtHeights` | `GET /block/heights` | The table of blocks |
| `storeLatestBlocks` | `GET /block/latest` | The table of blocks, with the fees of each block |
| `storeBlockTransactions` | `GET /transactions/block/HASH` | A block, its undo data, the spenders of its outputs |
| `storeBalances` | `GET /address/balances` | The record of each address |
| `storeAddressTxs` | `GET /address/ADDRESS/transactions` | The record of the address, then the id of each transaction |
| `storeTransactions` | `GET /transactions` | Transaction by id, the outputs it spends, the spenders of its outputs |
| `storeUnspents` | `GET /address/unspent` | The record of each address |
| `storeRawTransactions` | `GET /transactions/raw` | Transaction by id |
| `storePublish` | `POST /transactions` | The node, by RPC |

Three needs decide the design:

1. **Address to balance, history and unspent outputs.** `hw` asks the
   balance of every address of a wallet at every sync: thousands of
   addresses, most of them never used. This must be the cheapest question.
2. **Transaction id to full transaction**, with the script and the amount
   of each output it spends.
3. **Output to the transaction that spends it.** `hw` reads the `spender`
   of an output to find a payment in conflict and to refuse a sweep of a
   coin that is spent.

`hw` does not use extended public keys, events, tokens by category or the
blockchain.info routes of haskoin-store. They are not part of this design.

## Principles

1. **The index is derived data.** Everything in it can be computed again
   from the node's files. So a crash loses nothing: the indexer goes back to
   its last complete state and reads the newer blocks again.
2. **The node's files are the store of transactions.** A transaction is
   read from `blk*.dat` when a question needs it. The outputs it spends are
   read from `rev*.dat`.
3. **No random write during the first build.** Records are put in buckets,
   each bucket is sorted in memory, and the result is written from start to
   end.
4. **Numbers, not hashes.** Inside the index, a transaction is a 4-byte
   number. A hash is kept as a short prefix, and an answer is always checked
   against the full hash. One exception: the table of ids (`ids.dat`)
   keeps the whole id of each settled transaction, by its number, so that
   an answer that lists transactions by number does not read and hash
   each of them: the history of an address, the ids of a block and the
   spenders of a transaction ("Why these choices").
5. **Old blocks in files, new blocks in memory.** A reorganisation only
   changes memory.
6. **Every answer is exact.** A short hash only makes the index smaller. It
   never makes an answer wrong.
7. **No machine is assumed.** The indexer runs on most Linux machines, and
   a smaller machine only makes it slower. The count of threads comes from
   the system when the indexer starts, or from an option. The sizes that
   depend on memory, such as the count of buckets of the first build, are
   computed from the memory the indexer may use. The code is compiled for
   any processor of its family, never for the one that builds it: a faster
   instruction is used only after the processor says at run time that it
   has it, and plain C does the same work elsewhere. Every path of the
   node's files and of the indexer's own files is an option. The numbers of
   this document that name a count of cores or an amount of memory are
   measurements or estimates on one machine, not limits of the design.

## Words used in this document

- **Transaction number**: the position of a transaction in the main chain.
  The coinbase of the first block is number 0. It fits in 4 bytes until the
  chain has 4.29 billion transactions, which is about 19 years away at the
  rate of today.
- **Output number**: the same count for outputs. It needs more than 4
  bytes, so it is kept as two parts: the number of the first output of the
  block (8 bytes, in the table of blocks) and the position of the output in
  the block (4 bytes).
- **Address key**: the first 12 bytes of the SHA-256 hash of the output
  script of an address. Two different addresses share a key with a
  probability of about 1 in 10^11 over the whole chain, and nobody can
  search for a second address with the key of a given address (2^96
  attempts). An output without an address (a bare public key, a data
  output, a script that is not standard) has no key and is not in the
  address file. This is what haskoin-core and haskoin-store do.
- **Settled block**: a block at least 100 blocks below the best block. `hw`
  uses the same limit for its own settled block.
- **Settled files**: the files of the index. They describe the settled
  blocks only.
- **Tip layer**: the blocks above the last settled block in the files, kept
  in memory.
- **Fold**: to write blocks of the tip layer into the settled files, once
  they are settled.
- **Mempool layer**: the unconfirmed transactions of the node, kept in
  memory.
- **Table of blocks**: the file `blocks.dat`, which the indexer holds in
  memory whole.
- **Map of the chain**: the list of the blocks of the main chain, with the
  place of each block and of its undo data in the node's files. The indexer
  makes it from the node's files, as step 1 of the first build.
- **Kernel**: one of the eight small parts of the indexer that are written
  in C, because they do almost all the processor work of the first build.

## The settled files

| File | One record for each | Record | Size |
|---|---|---|---|
| `blocks.dat` | block of the main chain | header, place of the block and of its undo data in the node's files, first transaction number, first output number, counts of transactions, inputs and outputs, totals (weight, fees, output value), chain work (180 bytes) | 0.2 GB, held in memory |
| `txs.dat` | transaction, by transaction number | offset of the transaction in its block (4 bytes), position of its first output in the block (4 bytes) | 11.9 GB |
| `ids.dat`, the table of ids | transaction, by transaction number | its whole id (32 bytes) | 47.7 GB |
| `spenders.dat` | output, by output number | transaction number of the spender (4 bytes) and the index of its input that spends the output (2 bytes), or "none" | 24.2 GB |
| `undo-groups.dat` | group of 16 undo entries of a block, in the order of the blocks | offset of its first entry in the undo data of its block (4 bytes), CRC-32C of its bytes (4 bytes) | 0.75 GB |
| `txids` (base and recent) | transaction, sorted by id | first 8 bytes of the id, transaction number (12 bytes) | 17.9 GB |
| `addresses` (base and recent) | address, sorted by address key | see below | about 50 GB |
| `manifest` | | names of the current files, last settled block, counts, as lines of text | 1 kB |

The first five files are flat arrays: the place of a record is its number
times its size. A lookup is arithmetic, with no search. Their numbers have
the least significant byte first.

The `txids` and `addresses` files are sorted by a hash, so their keys are
evenly spread. Their numbers have the most significant byte first, so that
the order of the bytes is the order of the keys. Such a file is a sequence
of blocks of whole records, of 4 kB at most, and a record that is larger is
a block alone. A small table holds the first key of each block and its
offset. It is a file of its own, held in memory: about 0.3 GB for both
files. A search in that table gives the place to read, so a lookup is one
disk read. No format depends on the machine.

**The record of an address** starts with what `/address/balances` asks:

- its address key;
- the count of its transactions and the count of its unspent outputs;
- the total amount it received, and its balance.

Then come its lists:

- its unspent outputs, newest first: transaction number, position of the
  output among the outputs of its block, and amount of each, 16 bytes;
- its history: the transaction number of every transaction that pays it or
  spends from it, once each, newest first, each stored as the difference
  from the one before.

So one read answers `/address/balances`, without the lists. The history is
newest first because the routes list the newest transactions first. A long
history is stored in blocks of 1,024 numbers, each readable alone, with a
table of the blocks for a listing that starts deep in the history. The
newest transactions of a busy address are then read without the rest. An
address that was paid once and spent once takes about 26 bytes.

An unspent output is named by its position in its block, as in the funding
record of step 2 of the first build. Its index in its transaction is that
position less the position of the first output of the transaction, which
`txs.dat` holds. A listing reads `txs.dat` for each output anyway, to find
the transaction.

On Bitcoin Cash, the amount of an unspent output that holds tokens has
bit 62 set, the mark of the tokens. No amount reaches bit 51 (21 million
coins are less than 2^51 satoshis), so the mark leaves the amount whole,
and the record keeps its size and its format, version 1. Every sum of the
record (received, balance, the sum of the spent outputs of the base) and
every answer leaves the mark out. The mark tells a listing which outputs
need their whole script field, token prefix and locking script, which
only the node's block holds (edge case 11). A Bitcoin index has no mark:
its files keep their bytes.

**Base and recent.** Each sorted file exists twice: a large base, and a small
recent file that holds what changed since the base was written. A record of
the recent address file adds history and unspent outputs, and lists the
outputs of the base that are now spent, with their count and their sum, so
that the two starts give the balance. A lookup reads both and joins them.
The indexer writes the recent files again at each fold, under names that
hold the height of the fold (`txids-recent-978084`), beside those before
them: the manifest says which are current. When the recent files hold
2 GiB, after about 14 weeks on mainnet, the indexer joins base and recent
into a new base, the same bytes as those of a first build at that height
(see "Following the chain", "A join of base and recent"). Readers use the
old files until the new ones are complete.

`spenders.dat` is the one file that is updated in place: a fold writes the
spender of each old output that the folded blocks spend. A fold that stops
before its manifest undoes this write at the next start, from a journal
(see "A crash").

**The groups of undo entries.** A full transaction gives the script and
the amount of the output that each of its inputs spends, which are in its
entry of the undo data of its block, one entry for each transaction but
the coinbase. `undo-groups.dat` cuts the entries of each block into groups
of K entries from the first, K = 16, and holds for each group where it
starts in the undo data and the CRC-32C of its bytes. A full transaction
reads two records, its group's and the next, which says where the group
ends; it reads the bytes of the group from the `rev` file, 1.2 kB on
average on mainnet (an entry has 74 bytes on average), checks their CRC,
and steps over the entries before its own.
Without the file, it read the whole undo data of its block, 248 kB on
average in the last weeks, checked its double SHA-256 and stepped over
the entries before its own. The record of a group is found with no
search: the groups of the blocks below a block are a sum over the table
of blocks, which the index computes when it opens (4 bytes a block, 3.9
MB), and the group of a transaction is its position less 1, divided by
K. The end of the last group of a block is the end of its undo data,
whose size the table of blocks holds. The manifest holds K and the count
of groups: an index keeps the K that it was built with. "Why these
choices" says why the CRC, why K = 16 and why a file of its own.

**The table of ids.** `ids.dat` holds the whole id of each settled
transaction at 32 times its number: the double SHA-256 of the
transaction without its witness, its 32 bytes in the order of the hash,
which is the reverse of the order in which the node prints an id. The
`txids` file goes from an id to a number; the table of ids goes back,
from a number to an id. The history of an address, the ids of a block
and the spenders of the outputs of a transaction take their ids from it,
with one read for numbers near each other ("The cost of each
question"); before it, they read each transaction from the node's block
file and hashed it ("Against haskoin-store"). The two pairs of coinbases
with the same id (edge case 6) have the same 32 bytes at their two
numbers, so the answers that list them do not change.
Step 2 of the first build writes each id that the scanner computes at
its place, and a fold appends the ids of its blocks, which the tip layer
keeps for it. The index refuses a table with fewer than 32 bytes for
each settled transaction of the manifest. The table has no checksum:
"Why these choices" says why it exists and why it has no checksum.

**The folder `follower`** beside these files holds what the follower
remembers from one start to the next (see "Following the chain", "A
start"): `walk`, its walk of the node's files, and one file for each
block above the settled ones, named after its hash, with the summary of
the block (`.summary`). They are not part of the index, and the manifest
does not name them: a start makes again what is missing or wrong in them,
and the folder can be deleted, at the cost of one slow start. Each file
ends with its SHA-256, and each is written into a new file that is then
renamed.

**The file `lock`** of the folder is not part of the index either: no
manifest names it, and no step lists or deletes it. The program holds a
lock on it while it runs, so that a second indexer does not use the
folder ("One indexer on a folder").

## The three layers of an answer

An answer joins three layers, oldest first:

1. **Settled files**: all blocks up to the last fold.
2. **Tip layer**: the blocks after that, in memory. Between 100 and about
   250 blocks.
3. **Mempool layer**: the unconfirmed transactions of the node, in memory.

The tip layer and the mempool layer are immutable values. For each block, a
pure function computes a block summary from the bytes of the block and of its
undo data (`Scan.Summary`): the id of each transaction, what each address
gains and loses, and which outputs are spent. It scans the block with the
kernel of step 2 of the first build, so a fold writes the bytes that the
first build would write. A request takes the current value of the three
layers once and answers from it, so an answer never mixes two states of the
chain.

The tip layer (`Layers.Tip`) keeps, for each block, its record as
`blocks.dat` would hold it, its hash, the place of each transaction in the
block, and, for the fold, its groups of undo entries and the whole id of
each transaction. The other facts of all its blocks are in four arrays of
sorted records: the transaction ids, as in the `txids` file; the spender of
each output that a block of the layer spends; the outputs that pay an
address, as the funding records of step 2; and the spent outputs of an
address. One binary search finds the facts of a key in all the blocks of
the layer. Each fact carries the number of a transaction, so the facts
above a height are those from a number on: a reorganisation and a fold cut
the arrays there. The arrays are sorted again by the sort kernel when
blocks join the layer. On mainnet, a layer of 100 blocks takes 62 to 68 MB
of live data, and a layer of 243 blocks 160 MB, with what the follower
keeps of the node's files ("Following the chain", "Measured").

A transaction of the tip layer is read as a settled one is: its block in
the node's files, its place in the block, the undo data, and the spenders
of its outputs. Only a few small facts come from memory instead of the
settled files: the record of a block, the place of a transaction, the
spender of an output, and the transactions whose id starts with 8 given
bytes. The readers of the settled files take these facts from one
interface (`Settled.Confirmed`), which the settled files give alone or
with the tip layer joined (`Layers`). One reader then serves both layers,
and an answer that names a settled output spent at the tip needs no code
of its own. A reader for each layer would write each answer twice, and
their join once more. For an address, `Answers` joins the outputs that
the tip layer pays to it and spends from it to its record of the address
files: its balance, its counts, its history and its unspent outputs.

The rules that join the mempool to a balance are those of haskoin-store: the
confirmed balance loses the confirmed outputs that the mempool spends, the
unconfirmed balance is the mempool outputs that the mempool does not spend,
and the counts of transactions and of unspent outputs include the mempool.

## The first build

The first build has five steps. Steps 3 and 5 need only the files of step
2, so their order is free: the build runs step 3 first, so that the spend
records, 71.6 GB on mainnet, are deleted before step 5 writes its file.
Each step plans with the whole memory of the build, so the steps run one
after the other. "The build as one run" below says how they are joined.

**Step 1: map the chain (seconds).** Read the key of `blocks/xor.dat`, or
take a key of zeros, which masks nothing, when the node has none, as
Bitcoin Cash Node. Walk each `rev` file from record to record and read
only the count of entries of each undo record, 17 bytes. Then walk each `blk` file the same way and read
only the 80-byte header and the count of transactions of each block, 97
bytes. The undo files come first because the node can write during the
walk: every undo record that was seen then belongs to a block that is seen
after it. Link the headers by their previous hash, and give each block its
undo record (edge case 4). The node's best block, asked by RPC, names the
main chain. Without that answer, the main chain is the chain with the most
work among the chains whose every block but the first has an undo record:
on a node that is syncing, it ends at the last block that the node
connected. Check that the chain is the one of the network, at the heights
where the chains split (edge case 24): before any step reads a block. Number
the blocks, then number the transactions with the counts.

On a mainnet node at height 978,160, with 5,894 block files, the map takes
1.9 seconds and 0.63 GB of memory with 24 cores, and 1.3 seconds and 0.53
GB with 4 cores. The node had completed its sync and the files were in the
page cache of the system: when they are not, the drive decides the time.
Each read then waits for the drive, so the time depends on the files
walked at once, and not on the cores. With none of the files in the cache
(height 978,278), the map took 28 seconds with 4 files at once, 14 to 15
with 8, 6 with 24, 3.8 to 3.9 with 64 and 3.2 to 4.2 with 128, on 24
cores and inside 4 cores alike. So the map walks 64 files at once on
every machine (`BlocksFolder.walksAtOnce`), and so does the start of the
follower. It walked as many files as the build had cores, which made the
map 28 seconds inside 4 cores.
The map holds no value for a block. A block is a row of a few arrays, 260
bytes for each block, which the garbage collector does not copy. The first
version kept a value for each block in maps by hash, and took 25 seconds
and 3.5 GB on the same node.

**Step 2: scan (the long step).** One task for each file number N reads
`blk N` and `rev N` whole, on all cores. For each block of the main chain in
the file, the scanner finds the limits of each transaction without building
a value for it, and computes its id. It writes:

- the two fields of each transaction, at their final place in `txs.dat`;
- the whole id of each transaction, at its final place in `ids.dat`;
- the first 8 bytes of each transaction id, in a temporary flat file by
  transaction number, `txids.dat`. Steps 3 and 5 read these 12 GB, and
  not the 48 GB of the table of ids: step 5 reads them two to six
  times;
- for each input, a spend record of 22 bytes: the height of the block that
  made the output it spends, the first 8 bytes of the id of the transaction
  that made it, the output index, the number of the spending transaction
  and the index of the input in it. Spend records go to bucket files by
  range of height;
- for each output with an address, a funding record of 28 bytes: address
  key, transaction number, position of the output among the outputs of its
  block, amount. On Bitcoin Cash, the amount of an output that holds
  tokens has bit 62 set (edge case 11). For each input that spends an
  output with an address, a history record of 16 bytes: address key and
  transaction number. Both go to bucket files by the first bits of the
  address key;
- the totals of each block, for `blocks.dat`, in a temporary flat file by
  height;
- for each group of 16 undo entries of a block, where it starts and the
  CRC-32C of its bytes, at its final place in `undo-groups.dat`. The
  scanner computes the CRC as it steps over the entries, once the
  checksum of the undo record is proven, so it covers bytes that the
  node's checksum proved.

The script and the amount of a spent output come from the undo record, in
the order of the inputs. No lookup is needed, so each file is independent of
the others.

A funding record holds the position of its output in the block and not its
index in the transaction. With the first output number of the block, which
the table of blocks holds, the position gives the output number. So step 4
finds the bit of an output with no read of `txs.dat`, which is 12 GB and
does not fit in the memory of a small machine. The numbers of a record of a
bucket file have their most significant byte first, so that the first bytes
of a record are a sort key as they are.

The scanner fills arrays, and a fourth small kernel in C, the router,
copies each record of an array to the buffer of its bucket. A full buffer is
appended to the file of its bucket with one write. Each bucket has one
file, which every task appends to. Readers load block files ahead of the
scans, so that no core waits for the drive.

The step writes a marker last, after its files are on the drive: the tip of
the chain, the counts, the ranges of height, and the count of records of
each bucket file. A run that finds the marker of the same tip does nothing.
Any other run deletes the files of step 2 and starts the step again.

**Step 3: spenders.** An input names the transaction it spends by id, and
`spenders.dat` needs its number. A lookup for each of 3.58 billion inputs is
the usual bottleneck of an indexer. The undo data removes this lookup, as it
removed the lookup of the spent outputs in step 2: the undo record of an
input gives the height of the block that made the spent output. So the spend
records are grouped by range of height, and the step has one task for each
range. The outputs of a range are one part of `spenders.dat`. In a build
of mainnet on 24 cores in 192 ranges, the largest task held 386 MB, 318
MB when `spenders.dat` had 4 bytes for each output, before 2026-12-05.

A task loads the starts of the ids of the transactions of its range, and
puts them in an index in memory. Then it reads its spend records in pieces.
For each record, it finds the transaction with that start of id in the
block of that height, computes the place of the output, and writes the
number of the spender and the index of its input there. It builds its
part of `spenders.dat` in memory and writes it in one piece. The index
and this join are a kernel in C. The index holds every transaction of
the range, whatever its place in its block, so the order of a block
needs no rule: a block of Bitcoin Cash, whose transactions are in the
order of their ids since November 2018, can spend an output of a
transaction that comes after the spender (edge case 8).

The step also sets one bit for each unspent output. The bits are in memory
during the step (0.5 GB for mainnet), and the step saves them to a temporary
file for step 4. Tasks of two ranges can share a byte of the bits at their
border: a task writes the bytes that are all its own with no lock, and the
few bits at its borders under a lock.

Every spend record is checked, because a wrong undo record that the scanner
could not detect shows here. The step stops the build, with a message that
names the spend, on a record whose block holds no transaction with that
start of id, whose transaction has no such output, or whose output has a
spender already.

The step writes `blocks.dat` too, from the map of the chain and the totals
of step 2. The first transaction number and the first output number of a
block are the sums of the counts of the blocks before it, and they are
known only when step 2 is complete.

Steps 3 to 5 continue the build of the tip that the marker of step 2 names.
The node gets a new block about every ten minutes, and a build takes
minutes: a later step that took the best chain of the moment would not fit
the files of step 2. The blocks above that tip are not read. The indexer
follows them when the build is complete.

**Step 4: addresses.** The step has one task for each bucket of address
keys of step 2. A task loads the funding records and the history records
of its bucket, marks the funding records whose output is unspent, sorts
both kinds with the sort kernel, and writes one record for each address.
The buckets are in key order, so the file is the records of the buckets
one after the other.

The mark comes before the sort. A funding record names its output by
transaction number and position in its block, and the bit of step 3 is by
output number. Before the sort, the records are in the order of the scan,
so the block of a record is the block of the record before it or one near
it, and the bits are near each other. A small kernel in C sets the top bit
of the amount of each record whose output is unspent, in 8 ns a record.

The records are encoded in Haskell, in a buffer, with no value for each
record: 16 ns for a record of step 2. The size of the records of a bucket
is known only when they are encoded. So the tasks pass a turn in bucket
order: in its turn a task learns its place in the file and adds its
entries to the table of first keys, then it passes the turn and writes its
records itself. No thread writes for the others. The file and its table
are the same bytes on every machine.

A task takes the memory of its two files, and half as much for its
records, from the memory of the step. Over the whole chain the buckets are
fairly even, and the largest needs 1.0 GB. A bucket that needs more than
the memory of the step is refused before any file is written: with a
budget of 5 GB, that is a bucket of 2.9 GB of records, 4 times the largest
of mainnet. On 300 block files of 2026 alone, one address had 6.0 of the
192.5 million funding records, so a part of the chain can be less even
than the whole. The largest address of mainnet has 7.9 million funding
records, and the largest record has 28 MB.

Step 4 runs after steps 3 and 5: it needs the bits of step 3, and from
step 5 the transactions that share the first 8 bytes of their id (edge
case 6).

**Step 5: transaction ids.** The step reads `txids.dat` of step 2, which
holds the first 8 bytes of the id of each transaction, and writes the
`txids` file and its table of first keys. The records go to buckets by the
first bits of the id, and a bucket holds about 64 MB: 267 buckets for
mainnet. The ids are hashes, so the buckets are equal within 0.3%.

The step writes no temporary file. A first pass over `txids.dat` counts the
records of each bucket, so the place of every bucket in the file is known
before it is sorted. Then, for each group of buckets that fits in the
memory of the step, a pass reads `txids.dat` again and writes each record
of the group at its place in one array. The threads sort the buckets of
the group and write each at its place in the file. A machine with much
memory has one group and reads `txids.dat` twice (24 GB). A machine with 8
GB has three groups and reads it four times (48 GB). Bucket files would
cost 18 GB of writes and as many reads, and writes are the slower of the
two. Two small loops in C count the records and make them.

The file is the same bytes on every machine, whatever its processors and
its memory. Each bucket starts a block of the file, so the table of first
keys depends on the count of buckets, and that count depends on the count
of transactions only. A group holds two buckets at least, 128 MB, even
when the memory of the step is smaller: the step is then above its budget
by the difference. The alternative, smaller buckets for a smaller budget,
gave a file that differs from one machine to another, and millions of
buckets for a budget near zero.

**What the build takes from the machine.** The sizes above (about 500 ranges
of height, buckets of about 170 MB) are examples for a machine with much
memory. The build computes them: it runs as many tasks at once as the system
has processors, unless an option says otherwise, and it chooses the count of
ranges and of buckets so that the tasks that run at once fit in the memory
it may use. More buckets make each of them smaller, at no other cost than
more open files. A task of step 2 needs one block file and its undo file
(about 150 MB together) and its buffers, which hold the records that it
writes. The parts that do not shrink are
small: the table of blocks (0.2 GB) and one bit for each output (0.5 GB).
The smallest machine the indexer supports has 4 cores and 8 GB of memory:
the build must complete there, only slower.

`--build-cores N` gives the build N processors: the runtime gets N cores,
and each step plans N tasks. Step 5 sorts on twice as many threads as its
tasks, so that a thread that writes leaves its core to another sort, but
only as many sorts as its tasks run at once: the sort kernel runs outside
the cores of the runtime. Step 2 reads up to as many files ahead of its
scans as it scans at once, and these reads are not bounded: they wait for
the drive, which they read past the cache of the system (below). A build of the first 300
block files of mainnet (blocks 0 to 365,123, 43 GB) with 4, its cores
sampled each half second, used 3.7, 4.0 and 3.5 cores at most in steps
3, 4 and 5, and 1.8 at the median and 6.5 at most in step 2.

The scan of ids, which is the part of step 2 that exists, was measured on
the whole chain of a mainnet node at height 978,160: 5,894 block files and
787 GB. The node had completed its sync and the machine did nothing else.
No block failed in any run.

| | 24 cores | 4 cores, 8 GB allowed | 4 cores, 8 GB allowed |
|---|---|---|---|
| Files scanned at once | 24 | 4 | 8 |
| Time | 198 seconds | 342 seconds | 241 seconds |
| Speed | 4.0 GB a second | 2.3 GB a second | 3.3 GB a second |
| Transactions a second | 7.5 million | 4.4 million | 6.2 million |
| Most memory, the map included | 4.4 GB | 1.4 GB | 2.0 GB |

A task of this scan reads no undo file. It holds its block file and 52 bytes
for each transaction: 218 MB at most. With 24 cores the drive limits the
scan: the tasks spent four fifths of their time in the reads. With 4 cores,
a task reads, then scans, so a core waits while its task reads: 8 tasks on 4
cores were 42% faster than 4. The first build must therefore read ahead of
its scans, or run more tasks than cores.

Step 2 as a whole was measured on the whole chain of the same node, at
height 978,170, with its files written to the drive that holds the node,
and the machine idle. It read 787 GB of blocks and 110 GB of undo data, and
wrote 233.5 GB of bucket files and 23.9 GB of flat files. No block failed.

| | 24 cores | 4 cores, 8 GB allowed |
|---|---|---|
| Scans at once, and readers ahead | 24 and 24 | 4 and 4 |
| Time | 289 seconds | 476 seconds |
| Speed, blocks and undo data read | 3.1 GB a second | 1.9 GB a second |
| Most memory | 15.9 GB | 4.3 GB |
| Memory that the plan counted | 18.1 GB | 2.8 GB, and 0.5 GB for the map |
| Buckets of address keys, ranges of height | 435, 284 | 335, 219 |
| Most open files | 1,332 | 927 |

With 24 cores the drive limits the step: the threads spent 78% of their
time in the reads, 13% in the scanner, 1% in the router and 5% in the
writes. With 4 cores the reads took 57% and the scanner 31%. On the small
machine the step held 1 GB more than its plan counted, which was memory of
the garbage collector: 1.46 GB at most. In the whole build of today, with
the same machine and budget, the collector held 0.65 GB at most during
step 2, the map included, and the step held 86 MB more than its plan and
the map. The plan now counts 256 MiB for the collector.

**Reads past the cache of the system.** Since 2026-12-02, step 2 reads
each file of the node with `O_DIRECT`, in calls of 8 MiB into memory
aligned to 4 kB (`Build.Drive.readFileStart`,
`cbits/haskoin_indexer_read.h`). It reads each file once, so the cache
gains nothing, and the system no longer copies each byte into it and out
of it. A file system that refuses these reads is read through the cache,
with the same bytes. The scan of the blocks and undo data of block files
5,000 to 5,499 (77 GB) with their records (`scan-chain --records`, which
writes nothing), with the pages of these files dropped before each run,
was timed with and without the change, in turn, A B B A, with the nodes
stopped:

| | Through the cache | Past the cache |
|---|---|---|
| 4 cores, 8 GB allowed: time | 36.7 and 36.3 seconds | 24.7 and 26.2 seconds |
| 4 cores: speed | 2.1 GB a second | 2.9 to 3.1 GB a second |
| 4 cores: system time of the processors | 41 and 34 seconds | 22 and 17 seconds |
| 24 cores: time | 18.0 and 17.7 seconds | 13.5 and 13.5 seconds |
| 24 cores: speed | 4.3 GB a second | 5.7 GB a second |
| 24 cores: system time of the processors | 51 and 106 seconds | 22 and 19 seconds |

The load average was 0.6 to 4 before the runs inside 4 cores, and 4 to
12 before those on 24, from the runs before them. A whole build on 24
cores with the change, at height 978,084, wrote the same bytes as the
index of 2026-11-30: step 2 took 265 seconds at 3.4 GB a second, and the
whole build 402 seconds, against 279 and 426 seconds for the fastest
build before, after TRIM ("The drive decides step 2" below). It started
at a load average of 23, right after the scans; the two builds are one
run each.

The chain gave 3.58 billion spend records, 3.74 billion funding records
(92.5% of the outputs have an address) and 3.58 billion history records.
Over the whole chain the buckets of address keys are fairly even: the
largest file of funding records has 448 MB and the smallest 216 MB.

The plan of the step is computed from the processors, the memory budget
and the open files that the system allows. A later task gets an equal share
of the memory that is left after the bits of the outputs and the table of
blocks. A bucket is planned at half of that share, so that the true counts
can be twice the estimate without harm. The estimate comes from the bytes
of the block files: 4,600 inputs and 5,200 outputs for each million bytes,
where mainnet has 4,550 and 5,130. A scan with records holds 170 MB: its
block file, its undo file and 16 MB of arrays.

Steps 3, 4 and 5 were measured alone on the files that step 2 left for the
whole chain, with the machine idle and those files not in the memory of the
system, before they read these files past the cache (below). Both machines
wrote the same bytes.

| | 24 cores | 4 cores, 8 GB allowed |
|---|---|---|
| Step 3, time | 41 seconds | 61 seconds |
| Step 3, most memory | 5.8 GB | 1.9 GB |
| Step 3, read and written | 95.5 GB and 16.8 GB | the same |
| Step 5, time | 12 seconds | 40 seconds |
| Step 5, most memory | 17.4 GB | 4.6 GB |
| Step 5, read and written | 35.7 GB and 17.9 GB | 71.5 GB and 17.9 GB |
| Step 4, time | 60 seconds | 185 seconds |
| Step 4, most memory | 11.3 GB | 3.3 GB |
| Step 4, read and written | 161.9 GB and 49.0 GB | the same |

Step 3 left 457,169,008 outputs with no spender: the 4,039,245,749 outputs
less the 3,582,076,741 spend records. So every spend found its output, and
no output has two spenders. The threads of step 3 spent 38% of their time
in the reads and 60% in the kernel. The small machine was given a budget of
5 GB for each step, as for step 2: step 5 then makes 5 groups of buckets
and reads `txids.dat` 6 times.

The address file of the whole chain has 48.8 GB, for 1,566,380,781 address
keys, and its table of first keys has 213 MB. The addresses hold
159,803,548 unspent outputs and 18,401,897.14383717 BTC together. In step
4 the threads spent 40 to 49% of their time in the sort, 21 to 25% in the
reads and 13 to 18% in the encoding. A program in C that shares no code
with the indexer (`bench/check/addresses_check.c`) compared every record
of the file with the records of step 2 and the bits of step 3: the counts,
the sums, the unspent outputs and the whole history of each address.

**Steps 3, 4 and 5 past the cache.** Since 2026-12-02, steps 3, 4 and 5
read the large files that step 2 wrote past the cache of the system too,
by parts (`Build.Drive.withPartReader` and `readPart`): step 3 the spend
records of a range, in pieces of 2.6 MB, and the starts of its ids; step
5 the chunks of 32 MiB of `txids.dat`, in each pass; step 4 the two files
of a bucket, whole, and the bits of the unspent outputs. A read starts at the place asked rounded down to 4
kB and ends at a multiple of 4 kB, so a reader holds 4 kB more than its
largest part, and the plans count it. The reads of `txs.dat` and
`blocks.dat`, files of the index, go through the cache. The steps were
timed alone, with and without the change, in turn, A B B A, on the
files that a build of the chain to height 978,084 kept, with the pages
of every file of the build dropped before each step and the nodes
stopped. The load average was 3 to 31 before the runs, from the runs
before them.

| | Through the cache | Past the cache |
|---|---|---|
| 24 cores: step 3 | 44.3 and 47.2 seconds | 39.0 and 40.7 seconds |
| 24 cores: step 5 | 12.6 and 15.4 seconds | 11.6 and 17.5 seconds |
| 24 cores: step 4 | 59.6 and 72.1 seconds | 64.6 and 65.6 seconds |
| 4 cores, 8 GB allowed: step 3 | 65.1 and 62.4 seconds | 50.6 and 50.7 seconds |
| 4 cores: step 5 | 39.9 and 38.2 seconds | 29.1 and 27.4 seconds |
| 4 cores: step 4 | 174.9 and 179.3 seconds | 160.2 and 161.3 seconds |

Inside 4 cores the threads spent less than half as long in the reads:
93 to 104 seconds summed in step 3 before, 42 after; 66 before and 21
after in step 5; 152 to 161 before and 75 to 78 after in step 4. The
system time of the processors fell by 22% to 39%. On 24 cores the drive
limits steps 4 and 5, and their time stayed within the spread of the
runs: step 4 took half the system time, 92 and 96 seconds against 188
and 196, and step 5, whose one group reads `txids.dat` twice, found it
in the cache for the second pass before the change, so its threads read
for 90 seconds in place of 55. The most memory of each step stayed
within 0.5 GB of what it was. With the starts of the ids read through
the cache and the spend records past it, step 3 took 40.1 and 42.9
seconds on 24 cores, and 57.6 and 56.9 inside 4 cores, where reading
both past the cache took 38.9 and 41.0, and 54.5 and 56.6, in a series
that ran after the one above, where it had taken 50.6 and 50.7 inside 4
cores.

A whole build on 24 cores with the change, to height 978,084, wrote the
same bytes as the index of 2026-11-30, in 425.9 seconds: map 3.8, step
2 299.2, step 3 39.2, step 5 16.8, step 4 63.3. The build of the same
chain without the change, an hour before with a load average of 0.4,
took 428.4 seconds: map 1.5, step 2 291.4, step 3 44.8, step 5 16.5,
step 4 71.5. Steps 3, 5 and 4 took 119.3 seconds in place of 132.8;
step 2, which the change does not touch, read the same files 8 seconds
slower, and both builds were slower than the 402 seconds above in step
2 alone (265 seconds then). A whole build inside 4 cores and 8 GB, with
a budget of 5 GB and the node's files dropped from the cache first,
wrote the same bytes in 654.0 seconds: map 3.9, step 2 405.4, step 3
54.8, step 5 32.6, step 4 155.8, with 4.64 GB at most, in step 5. The
builds of 2026-11-30 and 2026-12-01 below, which read every file through
the cache, took 782 and 864 seconds on a drive that received no TRIM.

With the index of the input in the spend records and in `spenders.dat`
(2026-12-05), a whole build on 24 cores with a budget of 30 GB, to
height 978,084, took 573.1 seconds: map 3.8, step 2 396.8, step 3 54.9,
step 5 23.4, step 4 91.1. A build of the code before, just before it
with the node's files dropped from the cache in both, to height 977,984
(100 blocks fewer, 0.03% of the transactions), took 573.2 seconds: map
3.8, step 2 416.8, step 3 43.4, step 5 19.2, step 4 86.4. One run each,
slower than the builds above in step 2 and step 4 alike. Step 3 read
102.6 GB and wrote 24.9 GB in place of 95.4 and 16.8, and its threads
spent 515 seconds summed in the reads in place of 308, and 30.5 in the
writes in place of 9.0, while the kernel took 436 seconds in place of
418. On testnet4 inside 4 cores and 8 GB, eight builds in turn, A B B
A B A A B, at 164,538: step 3 took 1.19 to 1.23 seconds in place of 1.11
to 1.14, and the whole build 9.9 to 11.3 seconds in place of 9.8 to
12.2, with the files other than `spenders.dat` the same bytes.

This is a bucket sort on disk. The usual way to build such an index is to
write sorted runs and merge them. Here the keys are hashes, so buckets of
equal width hold equal amounts, and no merge is needed.

### The build as one run

`Build.FirstBuild.firstBuild` runs the first build from start to end: the
map, steps 2, 3, 5 and 4, the manifest, and the removal of the temporary
files. It reads the machine once, at the start, and every step plans with
the same two numbers: the processors of the runtime, and a budget of half
the memory that the system has available. Under a memory limit of the
control group of the process (cgroup v2), the room under the limit counts
when it is smaller. A setting replaces either number. A setting of
memory is for the whole build, its map included: the steps get it less
what the process grew by during the map, and a setting that the map
takes whole stops the build before any step. What the process held
before the build is not counted. The program builds at its start, but a
test process holds what the specs before it left: when the setting was
for the whole process, the specs that built an index after specs that
left 2 GB in their process had a budget of nothing, and step 4 refused
a bucket of 17 kB. The build reports
through a function that it is given, with typed events: a step started, a
part of a step is done, a step is complete with its cost, a part of the
files of step 2 is deleted, the manifest is written. It writes no text:
the program that calls it decides what its user reads.

**What a start does.** A build can stop at any point: a crash, a loss of
power, a stop by the user. Each start looks at the folders and continues:

| The folders hold | A start |
|---|---|
| The manifest | does nothing, but deletes the temporary files that a build kept, when it is told to |
| Nothing | maps the chain, takes the best chain of the node's files less its last 100 blocks, writes the hash of its tip to `BUILD/tip`, and runs every step |
| `BUILD/tip` and no marker: a stop inside step 2 | takes the chain that ends with that block, and runs every step |
| The markers of the steps that were complete | takes the chain of the marker of step 2, and runs the steps without a marker. A step that stopped inside starts again from nothing |
| The four markers, and no manifest | checks the size of each file of the index against the markers, writes the manifest, and deletes the temporary files |
| A marker of step 2 whose chain the node's files do not hold any more | takes the chain of now, and runs every step again |
| A marker of step 2 whose blocks are at other places in the node's files | the node was reindexed: scans the same chain again, and runs every step again |
| A step to run that needs a part of the files of step 2 that the build deleted | scans the same chain again, once: this happens when a new version of the indexer changed the marker of step 3 or 5 |

So a build that starts again continues on the chain of its first start,
and never on the best chain of the moment: the node gets new blocks while
the build runs, and the indexer follows them when the build is complete.

Four rules make every state of the folders one of these:

1. A step checks its inputs before it deletes anything: their markers, the
   parts of the files of step 2 that are still there, and the size of each
   file. A step that cannot run leaves the folders as they are.
2. A step that runs deletes first the manifest and the markers of the
   steps after it, then its own marker and its files
   (`Build.Step.startOver`). A marker is written last, under another name,
   then renamed, and the folder is synced: it is there whole or not at all.
3. The build deletes a part of the files of step 2 when no step that is
   left needs it: the spend records after step 3, `txids.dat` after step 5.
   It writes the deletion into the marker of step 2 first, then deletes the
   files, so the marker never promises a file that is gone.
4. The manifest is written after the four markers, and the funding
   records, the history records, the bits of step 3 and the folders of the
   steps are deleted after it. The manifest is the point after which the
   index is complete.

A marker starts with a line that names its step and the version of its
layout (`Build.Marker`). A marker of another version counts as no
marker, so the step runs again, and rule 2 deletes the markers of the
steps after it. Until the first release, a change of layout keeps the
version (edge case 21). The alternative, code that reads older markers,
would keep every older layout alive for files that a build deletes when
it is complete.

**The reindex check.** A reindex writes the blocks again, in an order that
the node chooses, so a block can be at another place with the same hash.
The marker of step 2 holds the SHA-256 of the places of every block and
undo record of its chain: the number of the file, the offset and the size,
4 bytes each. A start compares it with the places that the map gives the
same chain, and step 3 compares it again before it reads any block. The
digest of mainnet is a hash of 23.5 MB, which took 91 milliseconds. The
place of the tip alone would be cheaper, but a reindex can leave the last
block where it was and move the others.

**Room on the drive.** The build deletes each temporary file as soon as no
step needs it. A setting keeps them all, for measures. Measured on mainnet
to height 978,084, with the files of the build and of the index on one
drive, the room that the build took above what the drive held before:

| After | Room | What changed |
|---|---|---|
| Step 2 | 257.4 GB | the bucket files, `txids.dat`, `totals.dat` and `txs.dat` |
| Step 3 | 273.7 GB, the peak | `blocks.dat`, `spenders.dat` and the bits |
| Step 5 | 220.4 GB | the spend records deleted, 71.6 GB; the file of ids written |
| Deletion of `txids.dat` | 208.6 GB | |
| Step 4 | 257.6 GB | the address file and its table |
| The manifest | 95.2 GB | the build folder deleted: the index alone |

Since 2026-12-02, step 2 also writes `undo-groups.dat`, 0.75 GB, which
stays to the end: each row from step 2 on is 0.75 GB more, and the index
alone is 95.9 GB, measured.

Since 2026-12-04, step 2 also writes the table of ids, `ids.dat`, which
stays to the end too: 47.6 GB at this height (1,488,907,589 transactions
× 32 bytes). Each row from step 2 on is 47.6 GB more again. A build of
that day, with the room of the drive read each second, peaked at 322.6
GB above its start, at the end of step 3, where 273.7 + 0.75 + 47.6 =
322.1 GB was expected, and the index alone is 143.6 GB (143,590,235,019
bytes). On testnet4 at 164,607, the build peaked at 3.53 GB, and the
index is 1.48 GB, of which 0.48 GB are the table of ids.

Since 2026-12-05 a spend record of step 2 has 22 bytes, with the index
of its input, and `spenders.dat` 6 bytes for each output, in place of 20
and 4: 7.2 GB more in step 2 (3.58 billion records × 2 bytes) and 8.1 GB
more in the index (4.04 billion outputs × 2 bytes). A build of that day
peaked at 337.3 GB above its start, at the end of step 3, where 322.6 +
7.2 + 8.1 = 337.9 GB was expected, and the index alone is 151.7 GB
(151,667,219,247 bytes): every file but the manifest has the size of
the index of 2026-12-04 but `spenders.dat`, 24,230,952,678 bytes in
place of 16,153,968,452. A build of the code before, the same day at
977,984, peaked at 322.5 GB. On testnet4 at 164,538, the build peaked at 3.71 GB
in place of 3.52, and the index is 1.59 GB in place of 1.48.

A build that keeps its temporary files needs about 405 GB at its end: the
peak above, the file of ids and the address file. With the 897 GB of the
node's blocks folder, the build needs 1.23 TB at its peak.

**Measures of the whole build.** Measured on mainnet to height 978,084:
978,085 blocks, 1,488,907,589 transactions and 4,038,492,113 outputs. Each
run started from an empty folder. The small machine is simulated with
`systemd-run --user --scope -p MemoryMax=8G -p MemorySwapMax=0 taskset -c
0-3`, a budget of 5 GB, and the node's files dropped from the page cache
first. The runs of 2026-11-30 were made with the node stopped and the
machine idle. Those of 2026-12-01 walked 64 files of the node at once in
the map, ran with the two nodes of the machine, and came after a night of
builds on the same drive: their step 2 read 2.10 and 1.65 GB a second,
and the times of 2026-11-30 could not be made again until the drive
received TRIM ("The drive decides step 2" below).

| | 24 cores, 2026-11-30 | 24 cores, 2026-12-01 | 4 cores, 8 GB allowed, 2026-11-30 | 4 cores, 8 GB allowed, 2026-12-01 |
|---|---|---|---|---|
| Map | 4.1 seconds | 3.8 seconds | 28.1 seconds | 3.9 seconds |
| Step 2 | 306 seconds | 428 seconds | 454 seconds | 542 seconds |
| Step 3 | 47 seconds | 45 seconds | 66 seconds | 70 seconds |
| Step 5 | 12 seconds | 14 seconds | 45 seconds | 39 seconds |
| Step 4 | 76 seconds | 97 seconds | 188 seconds | 207 seconds |
| Whole build | 449 seconds | 591 seconds | 782 seconds | 864 seconds |
| Most memory | 21.8 GB, in step 5 | 19.1 GB, in step 5 | 4.65 GB, in step 4 | 4.67 GB, in step 5 |
| Most memory of the collector | 0.92 GB | 0.90 GB | 0.88 GB | 0.88 GB |

Every run wrote the same bytes, and so did a build that was stopped with
SIGINT inside step 2 and started again. The steps of the whole build hold
what the steps before them left in the process: 0.83 GB after step 2 on
the small machine, which is not memory of the collector. So each step gets
the budget less what the process holds beyond what it held when the build
read the machine. Without this, step 5 held 5.5 GB on the small machine.
The run of 2026-11-30 with 24 cores was made before this change, which
matters little with a budget of 28 GB.

**The drive decides step 2.** On 2026-12-01, the same build on 24 cores
took 574 to 732 seconds, and the times above could not be made again.
The build of commit 338af0d, from before the changes of 2026-11-30 and
2026-12-01, ran between the builds of the commit of the day, with the
two nodes of the machine running and no other work, each run right
after the one before:

| Build | Load average before | Step 2 | Read in step 2 | Whole build |
|---|---|---|---|---|
| 7e6f90f | 1.0 | 377 seconds | 2.38 GB a second | 574 seconds |
| 7e6f90f, an arena for each thread | 15.9 | 424 seconds | 2.12 GB a second | 618 seconds |
| 7e6f90f | 25 | 425 seconds | 2.11 GB a second | 592 seconds |
| 338af0d | 15 | 389 seconds | 2.31 GB a second | 580 seconds |
| 7e6f90f | 28 | 484 seconds | 1.85 GB a second | 680 seconds |
| 7e6f90f | 29 | 535 seconds | 1.68 GB a second | 732 seconds |
| 338af0d | 28 | 494 seconds | 1.82 GB a second | 686 seconds |

The load average before a run is what the run before it left. The old
build and the new took the same time, and so did one arena and an arena
for each thread. Every run used 2,360 to 2,500 seconds of user time of
the processors, and the times of steps 3 and 4 stayed within 43 to 47 and
96 to 123 seconds: only step 2, which reads the 897 GB of the node's
files, grew, with each run. In step 2 the drive stayed at 80 to 81 °C,
its limit of temperature being 81.85 °C, and read from 1.0 to 2.9 GB a
second over 30 seconds. The drive of that machine is encrypted with LUKS
without the option `discard`, so no TRIM reaches it, and each build
writes and deletes about 350 GB on it.

The drive then received TRIM: the encrypted volume was given discards
(`cryptsetup refresh --allow-discards --persistent`, then the logical
volume above it loaded again), and `fstrim /` freed 755.6 GiB. The next
build, of commit 003b484 on 24 cores, right after a start of the machine,
with the two nodes stopped as on 2026-11-30, went faster than any build
before, and wrote the same bytes as the index built on 2026-11-30:

| Build | Load average before | Step 2 | Read in step 2 | Whole build |
|---|---|---|---|---|
| 003b484, after TRIM | 0.7 | 279 seconds | 3.22 GB a second | 426 seconds |

Its map took 3.9 seconds, step 3 47, step 5 16 and step 4 76 seconds,
with 16.6 GB of memory at most. The drive went from 46 to 80 °C in step
2, as hot as in the slow runs: the heat did not slow them. This is one
run, and the nodes were stopped, where they ran in the slow runs; a
drive that slowed with each build points to the missing TRIM. A drive
of flash under disk encryption should receive TRIM, at least once a week
(`fstrim.timer`), for the build to keep its speed.

**The file of undo groups in the build.** Since 2026-12-02 step 2 also
computes the CRC-32C of each group of undo entries, and writes
`undo-groups.dat`. The build before and this one, in turn, A B B A
(this one, before, before, this one), on 24 cores in a scope of 40 GB
and inside 4 cores and 8 GB, with the nodes stopped, right after a trim
of the drive, at a load average of 1.3 to 1.4 before each run:

| Build | Step 2 | Whole build |
|---|---|---|
| 24 cores: before | 291 and 287 seconds | 422 and 417 seconds |
| 24 cores: with the groups | 296 and 287 seconds | 427 and 421 seconds |
| 4 cores, 8 GB: before | 405 and 407 seconds | 651 and 654 seconds |
| 4 cores, 8 GB: with the groups | 396 and 435 seconds | 643 and 685 seconds |

The time of the threads in the scanner grew by 1% at most: 984 and 996
seconds before, 989 and 992 after, on 24 cores; 1,013 and 1,015, then
1,030 and 1,019, on 4. The last run on 4 cores read the node's files at 2.06 GB a
second, where the others read at 2.20 to 2.26: its 30 seconds more are
the drive. The files of the first build with the groups of each series
were compared byte for byte: the files of the build before, and the
same `undo-groups.dat` on 24 cores and on 4. The scan of step 2 alone,
which writes nothing, on the 500 block files 5,000 to 5,499, took 13.6
seconds before and after on 24 cores, and 26.1 and 26.4 seconds before,
27.1 and 27.4 after, inside 4 cores; it ran before the trim. Before the
trim too, the first build with the groups took 510 seconds on 24 cores,
and the build before, right after it, 439: the runs of both after the
trim show that the drive made the difference.

**The table of ids in the build.** Since 2026-12-04 the scanner also
gives the whole id of each transaction, which it computes anyway, in an
array of its own, and step 2 writes it at its place in `ids.dat`, as it
writes `txs.dat`: on mainnet at 978,084, 72.3 GB of flat files in place
of 24.6, and 305.8 GB of writes in all in place of 258.1. The step
allocates the file whole at its start, as `txs.dat`. A scan holds 32
bytes more for each transaction of its arrays, 2.1 MB, which the plan
counts. The build of the commit before (c9d6be4) and this one were
timed in turn, A B B A (before, this one, this one, before), with the
nodes stopped, the node's files dropped from the cache before each run,
and a load average of 1.40 to 1.47 before each run:

| Build | Step 2 | Whole build | Room on the drive at the peak |
|---|---|---|---|
| 24 cores: before | 276 and 301 seconds | 411 and 436 seconds | 274.5 and 275.0 GB |
| 24 cores: with the table | 319 and 328 seconds | 454 and 461 seconds | 322.6 and 322.1 GB |
| 4 cores, 8 GB allowed: before | 415 seconds | 659 seconds | 274.5 GB |
| 4 cores, 8 GB allowed: with the table | 464 seconds | 710 seconds | 322.1 GB |

On 24 cores, step 2 took 35 seconds more on average, 12%, and the
whole build 8%; steps 3, 5 and 4 took the same time, 41, 18 and 66 to
69 seconds. The threads of step 2 spent as long in the scanner, 993 to
1,011 seconds summed, and 1,700 to 2,500 seconds more in the writes:
2,925 and 2,956 before, 5,411 and 4,606 with the table. The step writes
48 GB more on the drive that it reads 897 GB from, and the drive limits
it. The drive reached 81 to 82 °C in every run, its limit of warning
being 81.85 °C. The most memory of each step stayed within 0.4 GB: 13.3
to 13.6 GB in step 2, 14.0 to 14.1 GB in step 5. The series slowed as
it went, as the series of 2026-12-01 did ("The drive decides step 2"):
the build before took 25 seconds more in step 2 in its second run. A
build with the table before the series, at a load of 0.56, took 304
seconds in step 2 and 438 in all. Every build with the table wrote the
same bytes, and the builds before wrote the same bytes but for the
table and the line of the manifest that names it.

Inside 4 cores and 8 GB, with a budget of 5 GB, one run of each, the
build with the table first: step 2 took 50 seconds more, 12%, and the
whole build 52 seconds more, 8%. The threads spent as long in the
scanner, 1,026 and 1,024 seconds, and 609 seconds in the writes in place
of 366. The most memory was 4.6 GB in both, in step 5, and the drive
stayed at 76 to 77 °C at most.

What the steps leave is mostly memory that the C library keeps free in
its arenas after the threads of a step freed it, and the next step reuses
it in part: given the whole budget, step 5 held 5.51 GB, 0.14 GB more
than the map and the budget, and in the next run the process had grown by
0.98 GB at its start. With glibc 2.43, a program of 16 threads that took
and freed 1 to 24 MB at a time held 860 MB after it freed everything,
and `malloc_trim` gave none of it back. So the memory that is taken out
can leave a step less than it needs on a smaller budget: inside 4 cores
and 8 GB, the process held 0.84 to 1.05 GB more at the start of steps 3,
5 and 4, and step 4 needs its largest bucket, 1.0 GB, and the bits, 0.5
GB. With a budget of 2 GB, and as much left in the process, step 4 would
refuse a bucket that fits the budget. A step is therefore given no less
than it needs at least, when the
budget holds that: step 4 gets its largest bucket, which then runs alone,
and the process can be above the budget by what it grew by, at most. A
bucket that does not fit the budget itself is refused, against the whole
budget. Rejected: buffers given back to the system as soon as they are
freed (`mallopt` with a fixed threshold for `mmap`). It left the program
of 16 threads at 6 MB, but it made 25 MB buffers that 4 threads took,
filled and freed 6 to 12 times slower, and its cost on a whole build is
not measured.

**One arena, given back at the end.** `malloc_trim` gives back the free
blocks inside every arena, but it shrinks the end of the main arena
only, and what the threads of a step free stays at the end of their own
arenas. The program serves after the build, so it kept that memory as
long as it ran: on testnet4, 1,414 MiB after a build on 24 cores and 721
MiB inside 4 cores and 8 GB, where a start on the built index holds 329
MiB, and 1,119 and 720 MiB with `malloc_trim` at the end of the build.
So every program that links the library has one arena, which every
thread shares: a constructor of `cbits/haskoin_indexer_memory.c` sets
it when the program loads, before the runtime starts its threads, since
a thread keeps the arena of its first `malloc`. Set at the start of the
build instead, it left 1,266 MiB. The build gives back what `malloc`
holds free at its end (`Build.Machine.giveBackFreeMemory`). The program
then held 375 and 241 MiB after the build, which took 11.3 and 11.9
seconds, as the others, and wrote the same bytes. In a program of 16
threads that took, filled and freed 1 to 24 MB at a time, one arena left
2 MiB after `malloc_trim`, where the default left 386 MiB, and ran 0 to
20% slower, where the fixed threshold ran 3 times slower; with 4 threads
and 25 MB buffers, one arena ran as fast as the default, and the fixed
threshold 6 times slower. Between the steps, a step still takes again
what the steps before it freed, so the budget of a step is as above. The
measures of mainnet were made with an arena for each thread, and are not
measured again with one.

### Expected cost of the first build

| | Amount |
|---|---|
| Read from the node's files | 897 GB |
| Temporary files, written then read | 257.4 GB from step 2 and 0.5 GB from step 3, measured; 7.2 GB more from step 2 since 2026-12-05 |
| Final files written | 151.7 GB, measured |
| Processor time | about 1 to 2 hours of one core, so a few minutes on 24 cores |

The disk decides the time: about 1.5 TB of sequential reads and writes. At
2 to 3 GB per second this is 10 to 15 minutes, when every step keeps the
disk busy. No build does that all the time, hence my estimate of 15 to 30
minutes for the whole build. The measure is 7 to 7.5 minutes with 24 cores
on a drive that receives TRIM, up to 12 minutes on the same drive after a
night of builds without TRIM, and 11 minutes inside 4 cores and 8 GB with
TRIM ("Steps 3, 4 and 5 past the cache"), where the builds without TRIM
that read every file through the cache took 13 to 14.5 minutes ("The build
as one run"). Since step 2 writes the table of ids, the build takes 7.3 to
7.7 minutes on 24 cores, and 12 minutes inside 4 cores and 8 GB ("The table
of ids in the build"). With the index of the spending input, which step 3
writes since 2026-12-05, the first of the builds of 2026-12-06 took 475
seconds on 24 cores, 7.9 minutes ("Why the runtime keeps its default
options, all but the slice" has the eight builds). A slower drive or fewer cores make the build longer
in proportion, and an encrypted drive can lower the rate. The rate of the
reads is measured: on the development machine, whose drive is encrypted,
the scan of ids read the 787 GB of the block files at 4.0 GB a second, with
24 tasks. The rate of the writes is not measured yet. The folder of the
temporary files is an option: on a machine with a second drive, they can go
there, which removes most of the writes from the drive that holds the
blocks.

The node's blocks folder and the build took 1.17 TB together at the peak
of the build, at the end of step 3, and 0.99 TB after it: 897 GB of the
node, and 273.7 GB, then 95.2 GB, of the build, before the file of undo
groups added 0.75 GB to both, and the table of ids 47.6 GB: 897 GB and
322.6 GB, 1.22 TB, then 1.04 TB, with the table, measured.

## Following the chain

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

**The calls of the program** (`Follow.Loop`, `Follow.Node`). Before
build-order step 5, the program called the follower every 5 seconds,
with no hash. Now the node's message wakes the loop, and no timer runs
while the indexer hears the node: each block comes with its message, and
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

**Folds beside the calls.** A fold writes for 7 to 13 s on mainnet
today, and its recent files grow with each fold until the join of base
and recent ("A join of base and recent" below). Made in the call, it would hold the new
blocks and the mempool that long: a block that came during the fold, and
every change of the mempool after it, would wait for its end. So the
program folds in a thread of its own (`foldBeside`). The fold takes the
lowest blocks of the tip layer under the lock of the follower, writes
them without the lock, while `followTip` adds new blocks and the mempool
changes, and takes the lock again only to open the new index and
publish it, with the tip layer and the mempool of that moment. A chain
that would leave a block that the fold writes is refused, as any chain
that leaves the settled blocks: it is more than 100 blocks deep. The
start, which may fold several times before the server listens, folds in
the call. On mainnet, from an index settled at 978,084, with a tip layer
of 146 blocks and a fold due at the next block (`follow --beside --keep 2
--fold 144`, inside 4 cores, at a load of 1 to 4.7): the fold of 144
blocks wrote for 7.1 s; a new block that came 1 s into the fold was in
the layers 0.57 s later, against 0.20 s for a block alone, and two calls
with no new block took 0.024 s each. In the call, that block would have
waited about 6 s more. The regtest test of `Follow.Loop` checks that the
answers after such a fold are those of an index built at once.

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
and the next walk starts there. On mainnet the first walk takes 4 s when
the node's files are in the cache of the system. It waits for the drive
when they are not, so it reads 64 files at once on every machine
(`BlocksFolder.walksAtOnce`), as the map of the first build does. With
none of their pages in the cache, at about 978,280, it took 15.7 s with 8
files at once and 4.0 s with 64 on 24 cores, and 14.4 s and 4.4 s inside
4 cores and 8 GB, two runs each.

**The walk remembered** (`Follow.Remembered`). The node writes only its
last files, so a start a day later walked again 11,800 files of which a
handful changed. A start now writes what its walk found into the file
`follower/walk` of the index: for each file of the node, its stamp (its
device, its inode, its size, and the times of the last change of its
bytes and of its last change of any kind, to the nanosecond), where its
walk ended, and the blocks and undo records that it kept; and for each
of these blocks, the undo records that fit it. The next start stamps
every file, which takes 0.01 to 0.02 s, and walks again only the files
whose stamp is not the remembered one, and those that are not in the
file. It takes the records of the others from the file and sorts them
as records that it walked, with the table of blocks of this start: a
block that a fold settled since is found among them, and checked at its
place. A settled block in a file whose stamp did not change is where
the walk before found it. Three rules keep this as safe as a walk:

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
case (edge case 4), and the follower does not.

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
In this order:

1. It writes a journal: the block that the fold ends at, and the old
   outputs whose spender the fold writes in place.
2. It adds the records of the blocks at the end of `txs.dat`,
   `ids.dat`, `spenders.dat`, `undo-groups.dat` and `blocks.dat`, after
   the counts of the manifest. The summary of each block of the tip
   layer holds its groups of undo entries and the whole id of each of
   its transactions, which the scanner gave it.
3. It writes the spenders of the old outputs in `spenders.dat`, in place.
   It first asks the system to read the pages of these writes, all at
   once (`Build.Drive.readAhead`): a write of 6 bytes into a page that is
   not in the cache reads the page first, and ext4 does one write into a
   file at a time, so the writes would read their pages one after the
   other.
4. It writes the new recent `txids` file and its table of first keys,
   then the new recent address file and its table, under the height of
   the fold. A recent record is the record before the fold with the
   blocks of the fold on top (`Files.Address.Fold`). Each file is the
   one before it, read by parts of 64 MiB that start at its blocks,
   with the records of the fold put into each part
   (`Follow.Fold.writeRecent`): the new ids are merged in, and only the
   address records that the fold changes are decoded. The others are
   copied as runs of bytes. A block of the table starts at each part.
5. It replaces the manifest, in one rename.
6. It deletes the journal and the recent files before.

The follower then opens the new index, which shares the base files with the
one before, and publishes the layers with the shorter tip layer. A question
that took the layers before keeps the index before, and its recent files,
open until it ends: a file that is deleted while it is open stays on the
drive until it is closed. One fold a day, and not one for each block, keeps
the writes low. On mainnet a fold of 144 blocks adds 5.3 MB to `txs.dat`,
9.5 MB to `spenders.dat` (6 bytes for each of 1.6 million outputs; 6.3 MB
was measured with the records of 4 bytes before 2026-12-05) and 0.24 MB
to `undo-groups.dat` (30,592 groups,
for blocks 978,085 to 978,228), and 4 times as much to `ids.dat` as to
`txs.dat` (21.2 MB for blocks 977,941 to 978,084), writes the spenders of
330,000 to 437,000 older outputs in place, one page of 4 kB for each at
most, or two for the rare record that ends in the next page, and
writes the recent files again: 33 MB after the first fold, 192 MB after the
seventh. It took 10 to 13 s, of which 4 to 8 s wrote the spenders in place.
Since the fold reads their pages ahead (step 3), the spenders in place take
under 1 s ("Measured" below). A fold reads the recent files before it part
by part, so its memory does not grow with them.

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
   With it, it creates the two new files at their size at once, so that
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
4. It replaces the manifest, which names the new base files and no recent
   file, in one rename.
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
layer holds the new blocks meanwhile. A join takes under 3 minutes on
mainnet on the 4 cores of a server ("Measured"), less than a block. Rejected: a fold during the join, whose blocks the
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

A summary file holds 0.63 MB on average and 1.07 MB at most, so the folder
holds 64 to 154 MB. Since the table of ids, a summary holds the whole id of
each transaction too, 32 bytes each: the files of blocks 978,085 to 978,184
hold 0.72 MB on average and 1.32 MB at most. A fold deletes the files of
the blocks that it settles, a call the files of the blocks that left the
chain, and a start the files of the blocks outside its tip layer, which a
stop may have left. Rejected: one file for all the summaries, which each
new block would write again whole, and a file that only grows, which a fold
would have to cut. A file for each block is written once, and deleted once.

Before the start remembered, a follower that was stopped for a week,
1,108 blocks, started in 138 s on 24 cores and 151 s on 4 cores, with
its 7 folds. Since each spend reads only the one file of ids that holds
the block it spends (see "A new block"), a start with 201 blocks above
the settled ones of index D (978,084 to 978,285, no fold) takes 11.7 s
instead of 12.8 s on 24 cores, and 10.0 s instead of 13.1 s on 4 cores
(two runs of each, nothing else on the machine, the node stopped). A
fold of 144 blocks writes the same files as before.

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

- A start stopped 3 s into its fold. The next start repaired the index,
  folded and served at 978,217, and `txs.dat`, `spenders.dat` and
  `blocks.dat` were the same bytes as those of the index built at
  978,084.
- A program that served was stopped 3 s into the fold that block
  978,219 made, and ended 0.16 s after the signal. A request during that
  fold got its answer in 2 ms, from the layers before it. The next start
  repaired the index, folded it to 978,119 and served in 36 s. Its
  answers to 4,179 questions, with the tip layer, were those of a
  follower of another index at the same block.

**A reorganisation deeper than the tip layer** (more than 100 blocks) has
never happened on Bitcoin. The program then stops, and says that the
index must be built again: the user deletes it, and the next start builds
everything again. On a test network, where it does happen, a build takes
seconds to minutes.

### Measured

`bench/Follow.hs` measured the follower on mainnet, built for release, on
the machine of "The cost of each question", while the user's node ran and
took about one core. Index A is the first build at height 978,084, index
B the first build at 977,940, 144 blocks lower, and index C the first
build at 977,076, 1,008 blocks lower. Each follower went to block 978,184,
so B folds once and C folds 7 times, and both then settle 978,084, as A
does. The smallest machine is the scope of 4 cores and 8 GB of "The cost
of each question". The load average before each run is given: it fell
from an earlier build, with the processors 95% idle.

| Measure | 24 cores | 4 cores, 8 GB |
|---|---|---|
| Open the index | 0.6 to 1.0 s | 0.7 to 0.9 s |
| Walk all the node's files once, alone | 4 s from the cache, 16 to 19 s | 10 to 14 s |
| First start of A: 99 blocks above the settled ones | 8.1 s (load 11) | 19.0 s (load 4) |
| First start of B: 243 blocks above the settled ones | 28.6 s (load 8) | 25.9 s (load 6) |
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

The start of A on 24 cores walked the node's files from the cache, after
the walk alone: the start is mostly that walk. The largest resident
memory comes from the walk, which reads the start of every record of the
node's files: its live data stays under 1.05 GB.

**The file of undo groups in a fold** was measured on 2026-12-02, with
the nodes stopped, after a trim of the drive: a start at 978,285 with
`--keep 57`, which folds the 144 blocks 978,085 to 978,228, inside 4
cores and 8 GB, on a copy of the files that a fold writes, with the
pages of the node's files and of the copy dropped first. The program
before on the index that it built, and this one on its own, in the
order before, after, after, before, at a load average of 1.1 to 1.5:

| Measure | Before | With the groups |
|---|---|---|
| The fold, from the end of its journal to its end | 2.89 s, 2.72 s | 2.92 s, 2.66 s |
| The end of the flat files | 0.22 s, 0.21 s | 0.23 s, 0.22 s |
| The start, with the walk and 201 blocks summarised | 17.61 s, 17.29 s | 17.33 s, 17.19 s |
| Live data of the open index alone | 498.2 MB | 502.2 MB |
| Live data that the tip layer of 57 blocks and the walk add | 39.8 MB | 40.6 MB |
| Largest resident memory of the program | 2.29 GB | 2.29 and 2.30 GB |

**The start remembered** ("A start" above) was measured on 2026-12-02,
with the node stopped and nothing else on the machine: the load before
each series, 2 to 15, was that of the series before it. On a copy of
index A, with 99 blocks above the settled ones (`--best` 978,183) and
with 243 (978,327). `follow --start` times the start alone, without the
walk alone before it. Before each cold run, the node's files and the
folder `follower` were dropped from the cache (`sync`, then
`posix_fadvise` `DONTNEED` on each file). The program before the change
(old), the first start of the new program, with no folder `follower`
(first), and its restart, with the folder of the start before (restart),
ran in the order old, first, restart, restart, first, old; each cell
gives the two runs:

| Start | Blocks | Cache | 24 cores | 4 cores, 8 GB |
|---|---|---|---|---|
| old | 99 | warm | 6.09 s, 5.85 s | 5.08 s, 5.15 s |
| first | 99 | warm | 5.81 s, 5.60 s | 4.87 s, 4.98 s |
| restart | 99 | warm | 1.04 s, 1.04 s | 0.83 s, 0.83 s |
| old | 99 | cold | 8.13 s, 8.17 s | 8.04 s, 7.94 s |
| first | 99 | cold | 7.80 s, 7.83 s | 7.75 s, 7.76 s |
| restart | 99 | cold | 1.10 s, 1.11 s | 0.88 s, 0.87 s |
| old | 243 | warm | 12.70 s, 12.20 s | 10.44 s, 10.50 s |
| first | 243 | warm | 12.33 s, 12.28 s | 10.53 s, 10.24 s |
| restart | 243 | warm | 1.33 s, 1.35 s | 1.09 s, 1.10 s |
| old | 243 | cold | 14.62 s, 14.67 s | 13.39 s, 13.22 s |
| first | 243 | cold | 14.11 s, 14.46 s | 13.28 s, 13.21 s |
| restart | 243 | cold | 1.49 s, 1.48 s | 1.26 s, 1.22 s |

A first round of the same runs, half an hour before, gave 7.7 to 8.8 s
for the old and first starts with 99 blocks, 14.5 to 15.7 s with 243,
and 0.8 to 1.6 s for the restarts: the starts that walk every file
drift from one round to the next, the restarts do not.

The largest resident memory (`/usr/bin/time -v`), on 24 cores, then on
4: old 1.93 to 2.03 GB, then 1.83 to 1.86; first 1.75 to 2.01 GB, then
1.53 to 1.90; restart 0.82 to 0.84 GB with 99 blocks and 1.11 to 1.14
with 243, then 0.77 and 1.06 to 1.07. A restart walks no file, and holds
a third to a half less. On 4 cores the restart is faster than on 24: a
collection of the runtime stops every core.

Each part alone, by deleting the files of the other part before the
start: the walk remembered alone summarises every block, and also writes
the summaries; the summaries alone walk every file.

| Blocks, cores, cache | Walk remembered alone | Summaries alone | Both |
|---|---|---|---|
| 99, 24, warm | 4.43 s, 4.45 s | 2.32 s, 2.37 s | 1.04 s |
| 243, 24, warm | 11.00 s, 10.82 s | 2.55 s, 2.60 s | 1.33 s, 1.35 s |
| 243, 4, cold | 9.38 s, 9.29 s | 5.32 s, 5.31 s | 1.22 s, 1.26 s |

A restart after the node wrote new blocks, in the order start before,
restart, start before, restart. With 3 new blocks to summarise: the
start before at 978,180, then the restart at 978,183, 1.19 s and 1.34 s
on 24 cores, warm; the start before at 978,324, then the restart at
978,327, 1.76 s and 1.77 s on 24 cores, warm, and 1.55 s and 1.59 s
inside 4 cores, cold. With new files of the node: the last files of each
kind dropped from the remembered walk, as if the node had written them
since, in the order 2, 13, 160, 160, 13, 2. 2 files of each kind are a
day of blocks, 13 a week, 160 about three months (13,166 blocks):

| Files of each kind walked again | 24 cores, warm | 4 cores, 8 GB, cold |
|---|---|---|
| 2 | 1.45 s, 1.35 s | 1.32 s, 1.32 s |
| 13 | 1.47 s, 1.42 s | 1.40 s, 1.38 s |
| 160 | 1.52 s, 1.51 s | 1.40 s, 1.45 s |

So the walk is written at a start only: a restart after three months of
service walks 0.1 s more. The answers of a restart at 978,327, which
read every summary and walked no file, were those of a start of another
copy of the index with no folder `follower`, to all 4,295 questions of
`follow --compare`, with the tip layer and on the settled files alone.
On mainnet `walk` holds 0.7 MB, and a summary 0.63 MB on average and
1.07 MB at most: 154 MB for the folder with 243 blocks.

Index C folded 7 times at its start, one day of blocks each time: the
recent files grow by about 7 MB of ids and 20 MB of addresses a day, and
the time to write them by about 0.5 s a day. On 24 cores, at a load
average that fell from 19:

| Fold, settled height | Recent ids | Recent addresses | Their writing | The spenders in place |
|---|---|---|---|---|
| 1, 977,220 | 6.3 MB | 26.4 MB | 2.2 s | 8.1 s |
| 2, 977,364 | 10.4 MB | 48.2 MB | 2.8 s | 7.4 s |
| 3, 977,508 | 18.0 MB | 68.0 MB | 3.8 s | 5.3 s |
| 4, 977,652 | 25.4 MB | 87.7 MB | 4.0 s | 6.1 s |
| 5, 977,796 | 32.8 MB | 108.0 MB | 4.6 s | 6.1 s |
| 6, 977,940 | 40.3 MB | 126.9 MB | 5.3 s | 4.4 s |
| 7, 978,084 | 48.2 MB | 143.6 MB | 5.4 s | 3.8 s |

Index D, the first build at 968,148, 9,936 blocks lower than A, folded
69 times at its start to settle 978,084: 69 days of blocks, on 24 cores,
at a load average of 1.8 before the start. Its recent files grew by
22.3 MB a day on average: the ids by 7.7 MB, and the addresses by 20 MB
a day at first and 14 MB at the end, as addresses come back. Their
writing takes about 17 ms for each MB of either file:

| Fold, settled height | Recent ids | Recent addresses | Their writing | The spenders in place |
|---|---|---|---|---|
| 1, 968,292 | 7.6 MB | 29.9 MB | 2.5 s | 6.9 s |
| 10, 969,588 | 78.8 MB | 188.0 MB | 7.5 s | 3.4 s |
| 20, 971,028 | 162.2 MB | 331.4 MB | 9.8 s | 1.8 s |
| 30, 972,468 | 243.8 MB | 466.9 MB | 13.2 s | 2.6 s |
| 40, 973,908 | 324.4 MB | 601.7 MB | 15.8 s | 2.8 s |
| 50, 975,348 | 393.7 MB | 751.8 MB | 21.1 s | 4.1 s |
| 60, 976,788 | 468.5 MB | 887.9 MB | 22.7 s | 3.1 s |
| 69, 978,084 | 531.5 MB | 1,010.0 MB | 26.5 s | 2.5 s |

These folds wrote the recent files record by record. Since 2026-12-01 a
fold writes them part by part, and decodes only the address records that
it changes (step 4 of "A fold" above). On copies of index D, the fold of
144 blocks after its 69 folds was timed with each way in turn, A B B A,
with the pages of the index dropped before each run:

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

On 4 cores and 8 GB the same start took 151 s, at a load average of 23
that fell after a build: the spenders in place 6.9 to 9.6 s a fold, and
the recent files 1.3 to 3.7 s. Its largest resident memory was 2.8 GB,
and the tip layer and the walk held 70 MB of live data after the 7 folds.

All the tables above were measured before a fold asked the system to
read the pages of the spenders in place ahead (step 3 of "A fold"
above). On copies of index D, the same fold of 144 blocks, which writes
498,521 spenders in place, was timed with each way in turn, A B B A, on
2026-12-01. The pages of the index were dropped before each run, and
the nodes were stopped. Nothing else ran: the load averages of 4.3 to
9.4 before the runs came from the copy of 28 GB before each run, and
from the runs and the tests that came before.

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
| Load average before | 1.9 | 1.9 |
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
wallet of 5,000 addresses, 500 of them paid, before a join on 24 cores
(load 2.0), 9 times during it, and after it. The join took 68 s, and its
copy also held the bytes of the first build. The answers kept their speed:

| By 100 addresses | Before | During the join | After |
|---|---|---|---|
| Balances | 39 ms | 23 to 64 ms | 28 ms |
| The newest 100 transactions of each paid address | 33 ms | 16 to 49 ms | 17 ms |
| Those transactions whole, by 100 | 119 ms | 85 to 230 ms | 94 ms |
| Unspent outputs | 38 ms | 27 to 69 ms | 27 ms |

Copies of index D after its 69 folds joined 1.54 GB of recent files
into a base of 65.6 GB. Each then held the same bytes as index A, which
the first build made at 978,084. The records that both files hold are
joined, which makes this join longer. A join first decoded each of these
records whole, and wrote it again number by number. It now decodes only
the newest block of the base history, and copies the older blocks and
the unspent outputs as bytes (`Files.Address.Record.Parts`). On
2026-12-01 the two were timed in turn, A B B A, with the pages of the
index dropped before each run. On 24 cores the join has 4 threads; inside
4 cores and 8 GB it has 1, while the questions of the wallet below run
beside it ("The threads of a join" below):

| Measure | Records decoded whole | Bytes copied |
|---|---|---|
| 24 cores: the file of ids and its table | 12.8 and 19.7 s | 20.3 and 19.3 s |
| 24 cores: the address file and its table | 87.0 and 94.8 s | 51.9 and 49.9 s |
| 24 cores: the whole join | 100.5 and 115.0 s | 72.9 and 70.0 s |
| 24 cores: bytes allocated | 730 GB | 278 GB |
| 24 cores: the collector, of the time of the run | 32 s | 10 s |
| 24 cores: largest resident memory during the join | 2.9 and 3.1 GB | 2.8 and 2.8 GB |
| 4 cores and 8 GB: the whole join | 199 and 198 s | 156 and 164 s |
| 4 cores and 8 GB: the whole wallet during the join, median | 0.49 and 0.48 s | 0.45 and 0.41 s |
| 4 cores and 8 GB: the whole wallet during the join, most | 0.67 and 0.62 s | 0.54 and 0.53 s |

The file of ids is not changed. The copies of the join that copies bytes
held the same bytes as index A too (`cmp`). Each collection of the
runtime stops all the cores of the program, and the join allocated a
value of the heap for each number of a record that it decoded or wrote:
each byte of these records cost about 500 bytes of the heap. What it
still allocates is mostly the buffers of the bytes that it reads and
writes. With 1 thread, the join reads a part, joins it, then writes
it: it does not read the next part while it joins one.

Since the fold puts its changes into the recent address file with the
same walk of a part (`Files.Sorted.editPart`), a join allocates 284 GB,
for the same time: in turn with the join before, on 24 cores, it took
60.1 and 69.9 s, and the join before 71.9 and 69.4 s. The edits of the
walk are values of the heap, a few for each record that the join puts
in.

The most room on the drive was 67.39 GB on 24 cores: the address file is
created at the size of base and recent, 0.42 GB more than it ends with,
and the check asked 68.5 GB.

From the joins of index A and of index D on 24 cores, a join takes about
61 s and 7 s more for each GB of recent files: about 76 s at the 2 GiB
of a join, and about 100 s after 8 months without one, with about 5 GB
of recent files. The two were measured on two days, and a drive that
works for a long time slows down: this is an estimate.

Before the threads of a join were bounded, the join of another copy
inside 4 cores and 8 GB (load 1.9) had 4 threads, decoded the records of
both files whole, and took 102 s. The questions of the same wallet
shared the 4 cores with it:

| By 100 addresses | Before | During the join, 14 times | After |
|---|---|---|---|
| Balances | 59 ms | 25 to 216 ms | 40 ms |
| The newest 100 transactions of each paid address | 46 ms | 37 to 337 ms | 30 ms |
| Those transactions whole, by 100 | 310 ms | 299 to 1,423 ms | 220 ms |
| Unspent outputs | 35 ms | 33 to 273 ms | 27 ms |

The questions of the whole wallet took 0.45 s before the join, and
2.0 s at most during it.

**The threads of a join** (`Follow.Join.joinThreads`). The join took
those 4 cores from the questions. On 2026-12-01, inside 4 cores and 8 GB,
copies of an index made as index D was (a first build to 968,148, then 9
folds of 1,104 blocks to 978,084: 1.54 GB of recent files) joined while
the same wallet asked its questions again and again, with the pages of
the index dropped first, two runs for each count of threads:

| Threads of the join | The whole join | The whole wallet during the join: median | The whole wallet during the join: most |
|---|---|---|---|
| 4 | 104 and 126 s | 1.05 and 1.07 s | 1.7 and 2.4 s |
| 2 | 143 and 163 s | 0.54 and 0.55 s | 0.82 and 2.0 s |
| 1 | 213 and 213 s | 0.46 and 0.46 s | 0.61 and 0.67 s |

The wallet took 0.40 to 0.46 s before the join, and 0.33 s after it. A
join comes once in about 3 months, and questions come all day: so a join
takes one thread for each 4 cores of the program, at least 1 and at most
4. These joins decoded the records of both files whole. Since the join
copies their bytes (above), 1 thread takes 156 and 164 s in place of
213. On the 4 cores of a server by default, the join takes 1 thread and
under 3 minutes, and the questions stay within 0.15 s of their time
before the join.

What a join of 1 thread waits for was measured on 2026-12-02, inside 4
cores and 8 GB, on another copy of index D, with the pages of the index
dropped first and the nodes stopped: the join took 139.5 s. The
collector took 8.5 s of the 157 s of the run (`+RTS -s`), and the
program used 0.76 of one core on average: the join waits for the drive,
not for the collector. Buffers reused, in place of those that each part
allocates, could save at most those 8.5 s, so they were not written. A
join that reads the next part while it joins one would be faster, but
it would take more of the drive and of the cores from the questions, for
a run that comes once in about 3 months.

## The mempool and the node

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
  `getrawtransaction` and `getmempoolentry`, a transaction and the second
  it came, 500 in one request; `getconnectioncount` and
  `getblockchaininfo` every 10 s, for `/health`; `getnetworkinfo` at the
  start and every 10 s, for the program and the version of the node: the
  start refuses a node of the other chain (decision 2, edge case 24);
  `sendrawtransaction` for `POST /transactions`. The RPC gives the reason when the node refuses a
  transaction, which a peer never learns. A node that is still loading
  (error -28) did not look at the transaction: the indexer answers 500,
  as for a node that cannot be reached, where haskoin-store reads every
  error but "already" as a refusal and answers 400. The indexer reads the node's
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
for the transactions that came, and then follows the block. Each block
takes its transactions out of the mempool, and those that spend what it
spends, in the same value of the layers. This gives:

- **Nothing counted twice.** A transaction is read from the node when its
  change is made, after the blocks before it. One that a block confirmed
  meanwhile is no longer in the node's mempool, so it does not join. A
  `C` of a block that the layers hold already is skipped: after a `D`,
  the loop follows the best block that the RPC names, which may be ahead
  of the messages.
- **Nothing lost.** A message that the node dropped shows in the counter.
  The indexer then reads the whole mempool again, as at each connection:
  the list of ids between two reads of the best block that agree, then
  that block followed, then the transactions read, 500 in a request and 4
  requests at once, then the outputs that they spend found, and the new
  mempool replaces the old one whole. The messages that came meanwhile
  wait in the queue, and a change below the sequence of the list is in
  it already, so it is skipped.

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
record showed no cost: the program used 1.20 s of processor time
against 1.24 s before with Bitcoin Core, and 1.385 s against 1.368 s
with Bitcoin Cash Node (means of 4 and 6 runs a side, which differ by
up to 0.1 s), and it allocated the same bytes within 0.2 MB of 2 GB.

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
except for a moment while the indexer reads the whole mempool and the
node changes.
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

**Health.** `/health` makes the checks of haskoin-store from what the
indexer knows: the best block against the node's best header
(`getblockchaininfo`), at most 3 below; the age of the best block,
`--block-timeout`; the age of the last transaction or block,
`--tx-timeout`; the transactions still to read while the whole mempool
is read, against 10,000; and the node's peers, at least 1. As in
haskoin-store, the age of the last transaction and the transactions to
read are reported and decide nothing. The node's best header is asked
every 10 s, so a block may come after it: the indexer then gives that
block as the best header, which the comparison with haskoin-store
showed after a reorganisation. The node's peers count only
while the indexer follows the channel and has its whole mempool: while
the RPC does not answer, the channel cannot be heard or the mempool is
read whole, `/health` counts no peer, fails, and says why in its
warnings, so that `hw` does not sync with a mempool that may be stale.
The mempool part of the answer says one source to read a whole mempool
from, and `sync`: `synced`, `syncing` while it is read, `unknown` without
the node.

**Without the channel.** A node that publishes no `sequence` channel, or
whose RPC does not answer, is followed through its files every 5 seconds,
as before step 5, with no mempool. The indexer logs the trouble once,
with the line to add to `bitcoin.conf` when the channel is missing, asks
the node again every 5 seconds, and connects by itself when it can. On a
regtest node started again with the line, the indexer heard it within 5
seconds and read its mempool.

### Measured on mainnet

The program, built for release, inside 4 cores and 8 GB (`systemd-run
--scope -p MemoryMax=8G`, `taskset -c 0-3`), on a copy of the index of
978,084, with a node of Bitcoin Core 32.1 at 978,230. The machine was
not idle: the node built an index of its own and another program read
the chain, a load of 2 to 5 at the starts and of 0 to 7 over the hours:

- **The start.** The server listened 20 to 22 s after the start: the walk
  of the node's files and the 146 blocks of the tip layer. The walk then
  read 8 files at once. In the same scope, with the node's files out of
  the cache, the walk of `bench/Follow.hs` took 14.4 s so, and 4.4 s with
  the 64 files at once of the program now ("Following the chain"). The
  program itself was not timed again. The whole
  mempool, 32,093 to 32,511 transactions, was then read in 1.9 to 2.0 s:
  `/health` said `syncing` for that time, with the transactions still to
  read, and then `synced`. None was held.
- **The memory of the mempool.** The live data of the heap after the
  start (`+RTS -S`) was 648 MB with a mempool of 32,256 transactions,
  and 593 MB in a start whose RPC could not be reached: the mempool
  layer holds about 55 MB, 1.7 kB for each transaction, its bytes
  included. The read of the whole mempool raised the live data to 722 MB
  for a moment.
- **Over 1.6 hours.** The node published 29,259 messages: 28,393
  transactions in, 855 out without a block, and 11 blocks, with no gap in
  the counter of a second subscriber. The indexer followed the 11 blocks
  at their message, read the whole mempool only at its start, held no
  transaction, and `/health` answered 200 at each of 192 asks, with the
  node's best header and 10 or 11 peers. Its resident memory went from
  1,775 MB after the start to 837 to 1,095 MB, with a mempool of 25,500
  to 33,000 transactions.
- **The answers.** Every 5 minutes, 50 transactions of the node's
  mempool, chosen at random, were asked of the indexer: all 1,000 had
  the fee, the amount of each input and output, the size, the weight and
  the second that the node gives (`getmempoolentry`, `gettxout`). Twice,
  the indexer was asked for every transaction of the node's mempool,
  28,873 and 31,495: it gave each one, as unconfirmed.

### Measured in memory: the families of Bitcoin Cash

On 2026-12-06, a program apart (not in the repository) ran the code of
the mempool layer, built for release, on the regtest index, with
transactions that it made in memory: no node and no drive. It ran with
4 cores (`+RTS -N4 -qg`), each shape once, while a node of Bitcoin Cash
synced on the machine (a load of 0.4 to 1.6). Processor time:

| Shape | N | Before | After |
|-------|---|--------|-------|
| A parent of N outputs, then its N children, one call each | 1,000 | 0.149 s | 0.008 s |
| | 10,000 | 18.1 s | 0.094 s |
| | 50,000 | 517 s (*) | 0.51 s |
| The same family read as a whole mempool | 1,000 | 0.142 s | 0.003 s |
| | 10,000 | 16.4 s | 0.025 s |
| | 50,000 | 520 s | 0.135 s |
| The unspent outputs of an address that one parent pays N times | 10,000 | 0.118 s | 0.0003 s |
| | 50,000 | 2.09 s | 0.0012 s |
| A chain of N, one call each | 50,000 | 0.68 s | 0.62 s |
| A chain of N read as a whole mempool | 50,000 | 0.22 s | 0.18 s |
| A block in conflict with the parent of N outputs, which leaves with its N children | 1,000 | 0.0105 s | 0.008 s |
| | 10,000 | 0.65 s | 0.085 s |
| | 50,000 | 18.7 s | 0.59 s |
| A block in conflict with the first of a chain of N | 50,000 | 0.57 s | 0.51 s |

(*) The first 2,000 children took 20.7 s, 10.3 ms each: the time of
50,000 is that many times 50,000. Before, each child decoded its parent,
whose size grows with N: the time grew as N², and the parent of 50,000
outputs made 2.5 TB of allocation for one read of the whole mempool.
After, a child costs 8 to 10 µs whatever N. Such a parent is not
standard for Bitcoin Core, whose transactions are at most 100 kB, about
3,000 outputs. In the block of the parent of 50,000 outputs, the walk
that finds the descendants took 17.5 s before: it put each child at the
end of the list still to see, which it copied. It takes 0.054 s after.

On a mempool of 30,000 transactions shaped like the mempool of mainnet
(1 to 3 inputs and 1 to 3 outputs, a tenth in chains of 2 to 4), the
time did not change beyond the spread of the runs, in the order before,
after, after, before: a transaction that comes, 1.420 to 1.430 s for all
before and 1.401 to 1.431 s after (3 times); a whole mempool read, 0.264
to 0.285 s before and 0.276 to 0.279 s after (4 times); a block that
confirms 2,000 of them and conflicts with a chain, 0.027 to 0.029 s
before and 0.027 to 0.030 s after (3 times). The walk of the bytes for
the places of the outputs takes 24 ns a transaction of this shape, and
27 ns with a witness of two items for each input. The places cost 48.6
bytes of live memory a transaction of this mempool: 3 words in the
member, and an array of 16 bytes and the places. On the 1.7 kB that a
transaction of mainnet costs ("Measured on mainnet"), that is 3%.

### Following a node of Bitcoin Cash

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
  follows that block first. The node changes its mempool and its best
  block under one lock, so a list of the best block of the layers holds
  no transaction of their chain. The ids of the list that the indexer
  does not have are read as a whole mempool is read; the transactions of
  the mempool layer that the list lacks leave, with every transaction
  that spends their outputs. A comparison runs at each connection, from
  an empty mempool at the first, and when the RPC answers again after a
  failure: `/health` says that the indexer is not well until it ends. It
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
`/health` fails while the first comparison of a connection runs, while
the notifications are not heard, while the RPC fails, and when the node
is past its date of expiry; a comparison after a gap that fails is a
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
Bitcoin Cash, the list of a mempool of 206
transactions was 13,835 bytes, read in 0.26 to 1.68 ms, and of 34
transactions 2,311 bytes. On a regtest node of Bitcoin Cash Node 29.2.0
with mempools of transactions of one input and one output, at a load of
1.1 to 2.4:

| Mempool | List | Read of the list (median of 10, 4 times) | Start, whole mempool read | Processor time of a comparison |
|---------|------|------------------------------------------|---------------------------|--------------------------------|
| 1,000 | 67,033 bytes | 0.24 to 0.38 ms | 0.6 s | 0.002 s |
| 10,000 | 670,033 bytes | 1.49 to 1.90 ms | 0.6 s | 0.038 s |
| 100,000 | 6,700,033 bytes | 26.9 to 28.1 ms | 3.8 s | 0.67 s |

The processor time of a comparison is that of 300 seconds of the idle
indexer, which compares 10 times, less that of an empty mempool (0.31
s), divided by 10. At 100,000 transactions, 500 times the mempool of
mainnet that day, the comparisons every 30 seconds take 2.2% of one
core; at the size of mainnet, less than 1 ms each. A block of 10,000
transactions of the mempool was followed 0.64 s after the node made it,
and one of 10,000 that the indexer never saw 0.04 s after the node took
it; of 100,000, 2.15 s and 0.33 s after, at a load of 3.9 to 5.0. Each
of these blocks made the node drop messages, and the indexer compared
its whole mempool: no call for each transaction. On regtest nodes of
Bitcoin Cash Node (`bench/check/mempool_trial.py --net bchreg`, which
also runs on Bitcoin Core), the indexer agreed with the node at the
first check,
0.02 to 0.1 s after a transaction came, a block, a reorganisation, a
block that only left the chain, and a block of 600 transactions never
seen; 0.33 s after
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

## One indexer on a folder

The program locks each folder that it writes in, and holds the lock
while it uses the folder. The code is `Haskoin.Indexer.FolderLock`, and
`app/Main.hs` and `app/NodeStart.hs` take the locks; the module header gives the details.

### The problem

Nothing stopped two processes of the indexer on one folder. With
`--node`, a second start on the folder of a running index built or
followed beside the first, and only a port in use could stop it. With a
node of its own, a second start took the running node as its own ("A
node that outlived the indexer"), so that two indexers shared one node,
and the first that stopped stopped it for both. Two index folders whose
nodes are in one folder (`--node-data`) shared that node too. And two
first builds with one `--temp` deleted each other's files: a build puts
the folders of its steps right in that folder, and deletes the folder of
a step before it writes it again.

### The design

- **What is locked, and for how long.** The folder of the index, at once,
  before anything reads it, for the life of the process. The data folder
  of the node that the indexer runs, for the life of the process, with
  the file `indexer-lock` beside `indexer-node`: before any question or
  download when the folder is there, else after the questions of a first
  start and before the node is started. A `--temp`
  folder that is not the folder of the index, for the time of the first
  build, which alone uses it. Not the folder of a node that the user
  runs, in which the indexer writes nothing, but the folder itself of
  one that prunes on request, which a wallet index claims: from just
  before its claim to the end of the process ("One wallet index on a
  node of the user's that prunes on request"). A start that finds a
  lock held ends with a line that names it, and changes nothing.
- **The lock of the system.** `flock(LOCK_EX | LOCK_NB)` on a file of mode
  0600. The system releases it when the process ends, however it ends:
  after a `kill -9`, the next start takes it. So no file of a process
  number, which a dead process leaves behind, and the lock file of a
  folder is never deleted: a start that deleted a file that another
  process holds would lock a new file beside it. The descriptor is closed when the process
  runs another program, and the node is started with every other
  descriptor closed: a node that outlives a killed indexer holds no lock.
- **Two places, both at every start.** Some filesystems cannot lock, such
  as a network filesystem whose lock service does not answer. Each folder
  has a lock file in itself and one in `~/.haskoin-indexer/locks`, and a
  start tries both, the file of the home folder first. A lock held in
  either refuses the start. A start that takes one of the two goes on,
  and says on its standard error which one it took. A start that takes
  neither is refused. A choice of one place at each start would let two
  starts run whose lock services came and went between them. One case
  stays open: a start that took only the file of the folder, its home
  folder unable to lock, and a later start that takes only the file of
  the home folder, its folder now unable to lock.
- **What counts as "cannot lock".** Only the errors of `flock` that say
  that the filesystem cannot lock: `ENOLCK`, `EOPNOTSUPP` and `ENOSYS`;
  and `EBADF`, which NFS gives for an exclusive lock on a descriptor that
  is not open for writing (`flock(2)`), as that of a claimed node's folder.
  Any other failure of the file of the folder refuses the start, such as
  `EACCES` on the file of another user, whose indexer may run there.
- **The name in the home folder.** The device and the number of file of
  the folder, in hex, and the name of the lock file of the folder: every
  path to the folder, through a link or a bind mount, gives one name. The
  file holds the path of the folder, for a person who looks.
- **The files of folders that are gone.** A new folder has a new number,
  so each folder that is deleted, or deleted and made again, leaves a
  file in the home folder: 115 of 182 files there after a few days of
  trials (2026-12-11). Each lock of a folder first deletes the files
  whose path names no folder now, or a folder of another identity than
  the name. It deletes a file only while it holds its lock, and while
  the path still names the file that it locked; and a start checks, once
  it holds a lock, that the path still names its file, and locks the new
  one if not. So no file that a process holds is deleted, and no two
  starts hold two files of one name. One case gives a false refusal: a
  start that meets its file while a sweep holds it, which needs a folder
  with the number of a deleted folder, under another path, and two
  starts within microseconds. Rejected: a deletion of its own file at
  each stop, which a `kill -9` skips, so the sweep is needed anyway.
- **One machine.** The locks keep off a second indexer of this machine. A
  folder of a network filesystem that two machines use is not protected.

The library, the benchmarks and the tests take no lock: they use folders
of their own, and the folders whose bytes the tests compare would hold
one more file.

Two behaviours of a start change with the locks: a start makes the
folder of the index and its file `lock` before a check that may then
refuse it, and the folder of the node that the indexer runs holds
`indexer-lock`.

### What was rejected

- **The lock of a `Handle`** (`hTryLock` of base). On Linux it is a lock of
  `fcntl` on the open file, which `flock(1)` does not see, and the
  collector closes a `Handle` that nothing holds.
- **A record lock of `fcntl`** (`setLock` of the package `unix`). It
  belongs to the process, which a second lock of the same process does
  not meet, and the system releases it when any descriptor of the file
  closes in the process.
- **A file of the process number.** A process that dies leaves it, and a
  start must then guess whether the number is still its indexer.

## The node that the indexer runs

By default the indexer runs its own node: of Bitcoin Core on the
networks of Bitcoin, and of Bitcoin Cash Node on those of Bitcoin Cash.
`--node DIR` names a node that the user runs instead. One design serves
both programs: what differs between them is data, in `Networks` (the
arguments of the chain, the room) and in `Release` (the archives). This
section says why, how, and what was tried. The README says what the user
sees: "The node that the indexer runs", "The Bitcoin Core that the
indexer downloads" and "The Bitcoin Cash Node that the indexer
downloads".

### The problem

The indexer needs a node on its machine, not pruned, with one line in its
`bitcoin.conf`, run by the same user. A user who only wants a wallet had
to install Bitcoin Core, configure it, wait for it, and keep it running
beside the indexer. The indexer can do all of that: it then is one
program to start and to stop.

Three things must not go wrong:

- **The node's files.** A node holds the chain in 900 GB of files that a
  hard stop can damage, and that take days to download again. The
  indexer must never kill its node, and never start two on one folder.
- **A node that the user has already.** A user with a node must not get a
  second one, and a second download of the chain, by leaving out an
  option.
- **The program that runs.** A `bitcoind` that the indexer downloads must
  be the one that the project published and signed. And it must be the
  program of the chain: Bitcoin Core and Bitcoin Cash Node are both
  `bitcoind`, keep their files in `~/.bitcoin`, and take most of the same
  options.

### The design

The code is in `Haskoin.Indexer.Managed`, and the program wires it
(`prepareNode` of `app/NodeStart.hs`, then each mode starts the node). Each module is pure where it can be:

| Module | What it does |
|---|---|
| `Choice` | pure: which node the options ask for, and whether to ask before the first start |
| `Room` | pure: the room that a network needs, and the sentence that refuses a drive |
| `Program` | pure: which program a `bitcoind` is, from its `--version`, and which one to run |
| `Release` | pure: the archives of Bitcoin Core 32.1 and of Bitcoin Cash Node 29.2.0, with their SHA-256 |
| `Archive` | pure: one file out of a tar archive |
| `Fetch` | input/output: the program found, or downloaded and checked |
| `Command` | pure: the arguments of the node |
| `Spawn` | input/output: the start of the node's process, in C, confined, and the wait for its end |
| `Confine` | pure, with its input/output apart: what the system gives to confine the node, the paths of its rule, and the line that says it |
| `Node` | input/output: the start, the watch and the stop of the node |
| `Sync` | input/output: the wait for the RPC and for the first download |

**The settings are arguments.** `nodeArguments` gives `bitcoind` every
setting that the indexer needs on its command line. Bitcoin Core takes an
argument before the same setting of `bitcoin.conf`, so the indexer writes
no file, and the user keeps a `bitcoin.conf` in the folder of the node
for the rest: the cache, a proxy. A `bitcoin.conf` with a password of the
RPC, another port, `prune=550`, `listen=1` and another place for the
cookie changed nothing of what the indexer set, on regtest; its `dbcache`
was used. `-rpcpassword=` is among the arguments because a node with a
password writes no cookie file, which is how the indexer reaches the RPC
(`InitRPCAuthentication` of `src/httprpc.cpp` in Bitcoin Core 32.1).

Three arguments differ on Bitcoin Cash Node 29.2.0, which takes every
other one of Bitcoin Core (tried on regtest). It has no `-chain`: it
reads `-regtest`, `-testnet`, `-testnet4`, `-scalenet` and `-chipnet`,
refuses two of them at once, and takes the command line before the
file for each (`GetChainName` of `src/util/system.cpp`). The indexer
gives all five, with `=1` for the network only, so that a line of the
user's `bitcoin.conf` can neither move the node to another chain nor
stop it with two chains. Without `-nowallet` it makes and loads a
wallet, which Bitcoin Core 32.1 does not, and which the indexer does not
use. It has no channel `sequence`: the indexer gives `-zmqpubhashtx` and
`-zmqpubhashblock` one port ("Following a node of Bitcoin Cash"), which
`indexer-node` keeps under the name `sequence`, so that the file has one
format for both programs.

**Free ports, kept.** The RPC and the notifications listen on two
ports that the indexer finds free, on `127.0.0.1`, so that the node runs
beside another node of the machine. The file `indexer-node` of the data
folder keeps them, and the next start takes the same ones while no
program listens on them: a user's `bitcoin-cli` keeps its port. The node
accepts no connection from outside (`-listen=0`), and so needs no port of
the network. The ZeroMQ channel could be a Unix socket, but the RPC of
Bitcoin Core has none: both are TCP.

**A child in its own session.** The node is a child process of the
indexer, started in a new session: a Ctrl-C in the terminal reaches the
indexer alone, which then stops the node in its turn, after the server
and the follower. `-daemon=1` would hide the process from the indexer,
which could then neither wait for it nor see it end.

**The start, in C.** One function in C, `haskoin_indexer_spawn` of
`cbits/haskoin_indexer_spawn.c`, starts the node of both modes
(`Spawn`). It forks, and the child sets every signal to its default
action, empties its mask of signals, opens a new session, takes
`/dev/null` as its standard input and `indexer-bitcoind.err` as its
standard output and error, closes every other descriptor (the lock of
the folder of the index too), and runs the program with `execv`. `execv`
does not search the `PATH`: the program that runs is the file that the
indexer checked and asked for its version. A failure before the program
runs comes back through a pipe, with its step and its error, in the
message that the `process` package gave before. The pipe ends when the
exec closes the descriptors, a moment before the kernel sets up the
arguments of the program, and `/proc/PID/cmdline` is empty until then,
as for a zombie. The indexer knows its node by these arguments, so the
start answers only once `/proc` gives them, or the program has ended:
under load, a stop or a check right after a start took a node that ran
for one that had ended, and a stop then left it running. At a load of 25
on 24 cores, 2 starts in 2000 read an empty `/proc/PID/cmdline` at the
end of the pipe; each read gave the arguments 20 ms later.

The start is in C because wallet mode sets the death signal of Linux in
the child ("Driving the node"), which must happen between the fork and
the exec: the
`process` package has no hook there, and a fork in Haskell under the
threaded runtime may call there only what is safe after a fork in a
program with threads. One function for both modes keeps one start to
check.

The whole index starts its node with no death signal, and keeps its
takeover (below). The start in C made one difference for it: the node's
standard input is `/dev/null`, where the `process` package closed it, so
that the first file that the node opened took descriptor 0 (a pipe of
Bitcoin Core, `/dev/urandom` of Bitcoin Cash Node). Runs before and
after, with release builds on regtest of both programs, gave the same
command line of the node, the same lines on standard output and
standard error, the same exit codes, the same files `indexer-node` and
`indexer-bitcoind.err`, the same stop on SIGINT and SIGTERM, and the same
takeover after `kill -9`. The node's signals were the same, and its open
files differed by that descriptor alone.

**The confinement.** The node talks to strangers on the network all day,
and runs as the user. A peer that finds a flaw of the node would get
every file of the user. So each start of the node, the first and those of
the watch, in both modes, confines it with two means of Linux that need
no privilege (`Confine`, and the steps in `haskoin_indexer_spawn`):

- **Landlock** gives the node a rule of paths: write in its folder, which
  holds its blocks too (`-datadir` and `-blocksdir`); read and run the
  folders of the system (`/usr`, `/lib`, `/lib32`, `/lib64`, `/libx32`,
  `/bin`, `/sbin`, and the stores `/nix/store` and `/gnu/store`, which
  hold the programs of NixOS and Guix System, `/bin/sh` among them, and
  no secret by design); read `/etc` and the file that `/etc/resolv.conf`
  leads to; write `/dev/null` and read `/dev/urandom` and `/dev/random`;
  run the program, and its loader, and read its libraries, wherever they
  are. The paths come from the running machine: the program as the system
  finds it, its loader from the segment `PT_INTERP` of its ELF header, its
  libraries from `LOADER --list PROGRAM`, which runs no code of the
  program, and a library outside the folders of the system gets a rule
  on the file alone. Only the names of the folders of the system are
  fixed, those of the Filesystem Hierarchy Standard and the two stores;
  one that a system lacks is left out. On ABI 6 (Linux 6.12) and later, Landlock also keeps
  the node from signalling a process outside its confinement, and from
  connecting to an abstract Unix socket outside it.
- **A filter of system calls** (seccomp) refuses `socket(AF_UNIX, …)` with
  `EACCES`. Up to ABI 8, Landlock does not restrict a connection to a
  Unix socket that has a path, and the bus of the user's session is one:
  through it, the user's service manager starts any command, outside the
  confinement (`systemd-run --user`). The filter closes that door on every
  kernel; on ABI 9 and later, Landlock closes it too
  (`LANDLOCK_ACCESS_FS_RESOLVE_UNIX`), and a kernel before ABI 9 gets a
  rule without that right. The filter checks the architecture of each
  call before its number, refuses the calls of x32 and of the 32-bit
  table, whose numbers differ, and `io_uring_setup`, since a ring makes
  sockets without the call `socket`. It allows `socketpair`, whose two
  ends reach nothing outside. It answers with an error, not a kill: the
  nodes make such a socket for the cache of names of the C library only,
  which answers the same without it. The build has a filter for x86-64,
  AArch64 and 64-bit RISC-V; on another processor, Landlock alone
  confines the node, and the line of the start says that the Unix
  sockets stay open.

Not confined: the network, which the node needs, to any port of its
peers; the memory and the processors; the run of `bitcoind --version`
that tells which program a file is, in a temporary folder, which talks to
no one. `/proc` and `/sys` are not in the rule: the nodes read there
extra seeds of their random numbers and the count of the processors, and
take the count from the process's own set of processors when the read is
refused. A node given with `--node` is the user's to start.

The child takes its steps in this order: the death signal, the standard
streams, then `PR_SET_NO_NEW_PRIVS`, `landlock_restrict_self` and the
filter, then it closes every other descriptor, the ruleset too, and runs
the program. Landlock and the filter need `PR_SET_NO_NEW_PRIVS` before
them, and keep it across the `execv`. The ruleset is made before the
fork, so a path that cannot be opened is reported with its index, and a
path that is not there is left out. The death signal comes from the
kernel, not from the parent, so the scope of signals does not stop it,
and the indexer may still send SIGTERM into the confinement.

Before each start, a probe asks the system, in a child whose signals are
blocked, so that a filter around the indexer that ends a process ends
the child, not the indexer. The probe makes the five calls of the
confinement: the question of the ABI, a ruleset, `PR_SET_NO_NEW_PRIVS`,
`landlock_restrict_self` and the filter. Then:

- **No Landlock** (the question fails, or ends the child): a kernel
  before 5.13 or built without it (`ENOSYS`), Landlock not turned on at
  boot (`EOPNOTSUPP`), or a filter around the indexer, as in a container,
  that refuses the question (`ENOSYS` from podman, `EPERM` from Docker)
  or ends the process that asks (`SIGSYS`). The node starts as before the
  confinement, and a warning says why: the user loses nothing that they
  had, and learns what they do not have.
- **Landlock, and a later call fails**, in the probe or at the start: the
  node does not start, and the line names the call, the reason and
  `--node`. A confinement that falls away on an error would be none, and
  such an error is a defect of the rule, or a filter that allows the
  question and refuses the rest, which the user should see.

**The stop.** The indexer sends SIGTERM, on which both programs stop as
on their command `stop`, also while it loads its files, and waits with no
limit. It never sends SIGKILL, and a second signal to the indexer does
not end the wait: only the first signal counts. A node that has ended
already is not stopped again. The thread that waits for the node's
process learns of its end later than `/proc` does: until that thread
runs, the process is a zombie, whose `/proc/PID/cmdline` is empty. So the
stop looks at `/proc/PID/cmdline` too. Before, a stop in that moment said
"Stopping the node" for a node that had ended, and sent SIGTERM to a
number of process that the system may have given to another program. A
test saw it once under load, when a second indexer had taken the node
and stopped it.

**Lines that nobody reads.** No line of the program ever stops what the
program does (`written` in `app/Lines.hs`): a line is for a reader, and a reader
that has left or sleeps must not stop the indexer, nor leave half of it
running. A line that its output refuses is lost, and one that its output
does not take within one second is given up. Only the failures of the
write are caught: any other failure is seen as before.

So the stop never depends on its lines. On a standard output whose
reader has ended, as `| tee` that the same Ctrl-C stopped, each line
fails with a broken pipe: GHC ignores SIGPIPE, so the write throws.
Before, the line "Stopping." threw in the thread of the signal before
the server was closed: the indexer went on serving, a second signal
found the stop used, and after SIGKILL the node ran on, taken again at
the next start. Later, the stop went on, but GHC wrote the error of that
line on the standard error, which looked like a crash. Now the server
closes and the node gets SIGTERM, with its wait, the stop prints no
error, and GHC ends the program with the code 0, as it ends a program
whose standard output has no reader. On an output that nothing reads, as
a full pipe whose reader sleeps, a line of the stop is given up: the
node stops, and only the end of the process waits for the reader, to
write the lines that wait in the buffer.

While the indexer serves, its log goes to the standard error. On a
broken standard error, each line of the log is lost: the follower
follows the node, the watch of the node starts a node that ended again,
and a request whose answer writes a line is answered. Before, the first
line ended the thread that wrote it: the indexer served old blocks for
ever, and a node that ended stayed down. A failure of the follower still
closes the server, whatever its line does, and the program ends with the
code 1: an indexer that no longer follows its node must not serve. On a
full standard error, the log gives a line up after one second, then
gives its lines up at once for 10 seconds before it tries again. Else a
burst of lines, as the blocks of a reorganisation, would hold the
follower one second for each line. A reader that sleeps so costs the
follower one second in eleven at most, and the lines of those seconds
are lost. The standard error writes a line in one write, so that a pipe
takes it whole. An indexer that stops when its log cannot be written was
rejected: its clients would lose their server because nobody reads a
log, which is not a failure of what they ask.

**One node, and the order of the stop.** The indexer runs one node at
most, in both modes (`Haskoin.Indexer.Managed.Nodes`). The node has an
RPC of its own, on its port and with the cookie of its folder
(`withLinkedNode`). It stops at the end of the scope of its start. One
signal so stops everything from the inside out, in the order of the
code: the server, with its five seconds; the follower, which closes the
index; the node of the index, with its wait. The end of a scope runs
whatever its inside threw, so a stop that throws does not skip the
stops outside it. A list of stops that the signal runs was rejected:
its thread would stop the node that the bracket of its start stops too,
the program could end before that thread had waited, and an end that is
not a signal would stop nothing. A node that never ends holds the
program until `kill -9`, which stops a node started with the death
signal; the next start takes the node of the whole index again. A
second node, for a new first sync beside the index that answers, is not
built: "A new first sync" says why.

**A node that outlived the indexer.** An indexer of the whole index that
is killed leaves its node running, which is the safe outcome for the
node's files. (A node of wallet mode ends with its indexer instead:
"Driving the node".) The
next start reads `indexer-node`, and takes the process as its node when
`/proc/PID/cmdline` still holds `-datadir=` with this folder: the system
gives a number of process again to another program. The path of the
folder is made canonical first, so that two spellings of one folder are
one node. When the test fails for a node that does run, the second
`bitcoind` finds the lock of the folder and ends, and the indexer ends
with its line.

**One indexer for a node.** The indexer locks the data folder of its node
with the file `indexer-lock` before it looks for a node that runs there
("One indexer on a folder"). Without it, two indexes whose nodes are in
one folder took the same node, and the first indexer that stopped
stopped the node of the other. A folder that is there is locked before
any question or download: a second indexer is refused before it
downloads a `bitcoind`. A folder that is not there is locked after the
questions of a first start, which ask whether it exists, so that a
start that ends at a question leaves no folder behind.

**One network in a node folder.** Bitcoin Core and Bitcoin Cash Node
keep the blocks of mainnet in `blocks` of the data folder, and those of
a test network in a subfolder of its name. `--net btctest4 --node-data`
on the folder of a node of mainnet would start a node of testnet4 there,
which reads the `bitcoin.conf` of that node, and write the node file of
the indexer, which notes one node only, at the root. A start of either
mode refuses a data folder that holds the blocks of another network and
none of its own (`otherNetworkBlocks`), whoever made it, before it
locks it or writes in it. A refusal rather than a question: such a
folder is a mistake of the option most often, and another folder costs
nothing.

**A node that ends.** At the start of the indexer, a node that ends
before its RPC answers ends the indexer, with the last line of the node's
standard error. Later, the indexer starts the node again after 5 seconds,
and after twice as long, up to a minute, for a node that ends within a
minute of its start. The follower needs nothing new: it already connects
again to a node that comes back ("The mempool and the node").

**The first download.** A first build takes the chain as the node's
files hold it, so the indexer waits until the node says that its first
download is over (`initialblockdownload` of `getblockchaininfo`), and
prints the node's own measure of its progress at each hundredth. A
regtest node says for ever that its first download goes on while its best
block is old, and has nothing to download: the wait is over at once for
it. Only a first build waits. With an index, the indexer serves while the
node catches up, and `/health` says how old its best block is.

**The question.** `firstStart` decides whether the indexer starts its
first node without a word. It asks when the folder of its node is not
there, no option asks for its node (`--node-data`, `--bitcoind`), and
the machine shows one of two signs of a node of the user: a node of the
network has block files in `~/.bitcoin`, or the `PATH` has a `bitcoind`
that is not the program of the other chain.
The second sign is the wider one. It holds for a node whose files the
indexer cannot find, such as one installed from a package, with its
files in `/var/lib/bitcoind` and another user, or one with a `-datadir`,
and for a node that is stopped. Its price is one question to a user who
installed Bitcoin Core for the indexer alone, and a stop at the first
start of a service on such a machine, until an option answers. A look at
the processes that run was the alternative: it misses a node that is
stopped, and adds only a node started by a path that is not on the
`PATH`. The first sign is kept because the indexer can then name the
folder to give. The indexer asks `Run a node of its own? [y/N]`, and
takes anything but a yes for a no. With no terminal it cannot ask, and
stops with the two options. The rule is the same on every network: a
second regtest node costs nothing, but a rule with an exception is
harder to tell.

The two chains share `~/.bitcoin`, so the first sign reads the magic
bytes of the first block file (`firstFileNetworks`). On testnet4 they
differ, and the files of the other chain are no sign. On mainnet and on
regtest, Bitcoin Cash Node writes the bytes of Bitcoin Core, and the
sign holds for both chains: the question then names both networks, and
`--node` with the wrong folder is refused later, by the check of the
block of the split ("The version" of the README). Telling them apart at
the question would read the files up to block 478,559, most of the
chain of mainnet, for one sentence.

**The room.** Before the first start of its node, the indexer refuses a
drive with less room than the network took when it was measured (`needOf`):
910 GB for the node of mainnet and 338 GB for the first build, and on
Bitcoin Cash 254 GB and 113 GB ("Room on the drive"). These are lower
bounds, which the chain outgrows: they refuse for
certain, and accept without a promise.

**The program.** The indexer takes `--bitcoind`, then the `bitcoind` of
the `PATH`, then the one that it downloaded before. It asks each one
`--version`, whose first line names the program and its release
(`identityOf` of `Program`), and runs no program of the other chain:
`--bitcoind` of the other chain ends the indexer, as the user's mistake,
and one of the `PATH` is passed over with a line, since a machine with a
node of each chain has one of them first on its `PATH`. A program that
names neither, such as a build of another project, runs with a line, as
before: the check of the node's version warns of it at its start. The
indexer asks in a temporary data folder, which it deletes after:
Bitcoin Core 32.1 makes its data folder, `~/.bitcoin` by default, and
writes `settings.json` in it before it answers `--version`. Otherwise it asks
`Download it? [Y/n]`, with the address, the size, the place of the
program and the hash that it holds: a program that downloads another
program and runs it says so first. The Enter key alone is a yes, since a
user with no `bitcoind` who starts the indexer wants its node. An answer
that the indexer does not understand is a no, and a program with no
terminal downloads nothing: it ends with what to do. After a yes it
downloads the archive for the machine, of Bitcoin Core 32.1 from
`bitcoincore.org`, or of Bitcoin Cash Node 29.2.0 from the release of
the project on GitHub, where its download page links. It computes the
SHA-256 with its own kernel, and keeps `bitcoind` out of the archive only
when the hash is the one in `Release`. It keeps the program in
`~/.haskoin-indexer/bitcoin-core-32.1` or
`~/.haskoin-indexer/bitcoin-cash-node-29.2.0`, for every network of the
chain: a machine with indexers of both chains keeps both. Bitcoin Cash
Node publishes no archive for 64-bit RISC-V, and the indexer says so.

**The date of expiry.** A release of Bitcoin Cash Node refuses the calls
of its RPC after the date of the next upgrade ("Following a node of
Bitcoin Cash"). The indexer never starts its node with `-expire=0`: a
node past its date may follow rules that the network has left, and the
choice to run one belongs to the user, in the `bitcoin.conf` of the
folder. The lines of the expiry then say what to do with a node of the
indexer, a newer `bitcoind` or a newer indexer, in place of "update the
node" (`RunBy` of `Follow.Node`). A first start whose node is past its
date cannot wait for the chain: the indexer stops the node and ends.
It reads the tar archive itself (`Archive`, 40 lines of code): the layout is 512
bytes of header before each file, and the alternative was one more
package for one file of one archive.

### What was rejected

- **`bitcoind` in the repository.** 18 MB for each of three machines in
  every clone, for ever in the history, and again at each release of
  Bitcoin Core. A hash in the source proves as much: the hash is what
  review reads.
- **A check of the signatures in the indexer.** It needs OpenPGP and a
  choice of trusted keys inside the indexer. The README gives the steps
  to check the hashes against the signed lists of each release, once.
- **A program told by its path or its name.** Both programs are
  `bitcoind`; only `--version` says which one runs.
- **A `bitcoin.conf` written by the indexer.** The file belongs to the
  user, and a merge of two authors' settings in one file is where
  mistakes come from.
- **A stop through the RPC.** SIGTERM does the same and needs no RPC that
  answers, as while the node loads its files.
- **An option to forbid the download, or to allow it in advance.** The
  indexer asks before each download, and `--bitcoind PATH` means none. A
  service with no terminal and no `bitcoind` cannot download: the
  indexer is started once in a terminal, or Bitcoin Core is installed.
  An option that says yes in advance would bring the download back to
  where no one reads the question.
- **A container for the node.** It confines more, the network too, but
  needs a runtime that the indexer cannot assume on most machines.
- **A program between the indexer and the node** that confines and then
  runs the node. The death signal of wallet mode would follow that
  program, and the start would have one more file to find and check.
- **The network rules of Landlock** (ABI 4). The node connects to any
  port of its peers, and listens on two of the loopback: a rule of
  ports would allow all that the node does.
- **A filter on `connect`.** A filter of system calls cannot read the
  path of a socket, which is in the memory of the process: it can only
  refuse to make the socket.
- **An option to turn the confinement off.** A system that cannot
  confine is seen at the start, and the node then starts as before; a
  user who wants a node that the indexer does not confine runs it and
  gives `--node`.

### Tried

- **regtest.** A start with no option builds an index of block 0, follows
  101 blocks mined through the node's RPC, and stops its node. A node
  killed with SIGKILL was started again 5 seconds later, and the follower
  connected again. An indexer killed with SIGKILL left its node, which
  the next start took. A second `bitcoind` on the folder ended the
  indexer with Bitcoin Core's line on the lock.
- **testnet4, from an empty folder.** The node of the indexer downloaded
  164,707 blocks in 2 minutes 23 seconds from a node of the same machine
  (`connect=` in the `bitcoin.conf` of its folder), with 61 lines of
  progress. The build then took 1 minute 14 seconds, and the indexer
  served the best block of the other node. The folder of the node had
  15.0 GB, the index 1.0 GB, and the index folder 3.0 GB at the peak of
  the build, as sampled every 0.3 seconds.
- **A stop during the first download**, at 16%: the node stopped, and the
  next start went on from 17% to the end. Three signals in a row gave one
  stop, with no node left.
- **The question before the download**, with no `bitcoind` on the
  `PATH`: a no and an answer that is neither started nothing and left no
  file, a start with no terminal ended with what to do, the Enter key
  alone downloaded, and the next start asked nothing.
- **The download.** With no `bitcoind` on the `PATH`, the indexer
  downloaded the archive for x86-64 from `bitcoincore.org`, 93.9 MB,
  and kept a `bitcoind` with the bytes of the one that `tar` takes out of
  the same archive. The archives for 64-bit ARM and 64-bit RISC-V have
  the hashes of `Release` too, and `bitcoind` at the same path; no such
  machine ran the indexer.
- **The question**, on a machine with a testnet4 node in `~/.bitcoin`: a
  no started nothing, a yes started a node that downloaded from the
  network, and a start with no terminal ended with the two options. On
  the same machine, whose `PATH` has a `bitcoind`, a start on regtest
  asked for that program: a no and an empty answer started nothing, a
  yes started the node, and the next start asked nothing. `--node-data`,
  `--bitcoind`, and a `PATH` with no `bitcoind` asked nothing.

- **Bitcoin Cash Node, December 2026.** On regtest, with no `bitcoind`
  of Bitcoin Cash Node: the Enter key alone downloaded the archive for
  x86-64 from GitHub, 33 MB, and kept a `bitcoind` with the bytes of the
  one that `tar` takes out of it; the node had the five arguments of
  the chain, no wallet, the two notifications on one port, and no port
  for other nodes; a payment was unconfirmed, then confirmed, then kept
  after a stop and a start that asked nothing. An archive with one byte
  changed was refused, and nothing of it was kept. A `bitcoind` of
  Bitcoin Core on the `PATH` was passed over with its line, and the
  downloaded one ran; `--bitcoind` of the other chain ended the indexer,
  on each chain. Bitcoin Core 32.1 asked `--version` with the `HOME` of
  the trial made `~/.bitcoin` there, before the temporary data folder;
  with it, nothing.
- **testnet4 of Bitcoin Cash, from an empty folder.** The node of the
  indexer downloaded 335,523 blocks from the network in 5 minutes, and
  the build took 12 seconds. The index then followed the chain for 30
  minutes with `/health` well. A build up to the node's best block held
  its 475,105 unspent outputs and their total amount
  (`bench/check/totals_check.c --cash`). The folder of the node had
  0.41 GB, the index 0.13 GB, and the index folder 0.21 GB at the peak
  of the build, as sampled every 0.1 seconds.
- **The date of expiry**, moved by `upgrade2027activationtime` in the
  `bitcoin.conf` of the folder: past it, the node refused the indexer's
  calls one second after its start, `/health` failed with the line of a
  node of the indexer, and a first start on testnet4 stopped the node
  and ended with 1; 10 days before it, the line came at the start.
- **The confinement, December 2026**, on Linux 7.0 (Landlock ABI 8) on
  x86-64, with Bitcoin Core 32.1 and Bitcoin Cash Node 29.2.0 on
  regtest. Through its RPC, Bitcoin Core could not read a file outside
  its folder (`loadtxoutset`: "Couldn't open file") nor write one there
  (`dumptxoutset`), and did both inside it; Bitcoin Cash Node could not
  read a `loadblock` file outside. A `debuglogfile` outside ended Bitcoin
  Core at its start with its line. A `blocknotify` command wrote in the
  folder of the node, and not outside. With a proxy on a Unix socket
  outside its folder (`proxy=unix:`), Bitcoin Core connected to it when
  not confined, and with Landlock alone; with the filter too, it logged
  "Cannot create a socket", and ran on. Each program, in both modes, went
  through 5 starts with the rule and the filter: the RPC, the ZeroMQ
  notifications, REST, `pruneblockchain`, SIGHUP, a `debug.log` over 10
  MB cut at the start, `-reindex`, SIGTERM, and a start after SIGKILL,
  with no refusal in its log. A program whose library is in a folder of
  its own ran with the rule of `Confine`, and failed without the rule of
  that file. On testnet4, with the arguments of wallet mode and real
  peers, a confined Bitcoin Core found 5 addresses from its DNS seeds,
  took 165,554 headers and 70,768 blocks in 4 minutes, and stopped on
  its RPC; Bitcoin Cash Node found 7, and took 335,800 headers and
  172,318 blocks. Under `strace`, the system refused each node only the
  two Unix sockets of the cache of names of the C library, which then
  asked the resolver of the system, and its reads in `/proc` and `/sys`.
  The indexer itself, built for release before the confinement and
  after it, went through the same 15 starts and stops on regtest of
  each program, its own node killed, taken again, or given with
  `--node`: the transcripts differ by the line of the confinement, by
  the node's `NoNewPrivs` and `Seccomp` in `/proc`, and by a SIGINT
  that comes while the indexer prepares the confinement, which now
  stops it before the node starts.

Not tried: a node of mainnet that the indexer runs, of either chain. The
machine of the trials has not the room for a second chain. The parts
that differ from testnet4 are the sizes and the hours.

The tests run the start, the watch and the stop with a shell script in
the place of `bitcoind`, which runs until SIGTERM
(`test/data/managed/fake-node.sh`), and the download against a server of
the test with a small archive that GNU tar wrote. Another script answers
`--version` as Bitcoin Core does, with a write in its data folder
(`fake-version.sh`): the tests show that the indexer asks in a folder of
its own, for the line of each program, and deletes that folder. One case runs the
`bitcoind` of the `PATH` on regtest, and is pending on a machine without
one.

The start in C is checked on real children, in C under the sanitizers
(`cbits/check/spawn_check.c`) and from Haskell (`Managed.SpawnSpec`):
every signal at its default and an empty mask, no descriptor above 2
(the lock of a folder held, and a descriptor left open across an exec),
a failed exec with its error, and the death signal. A child with the
signal ends when its parent is killed with SIGKILL, and lives while its
parent and the thread that started it live; a child without it outlives
its parent. Confined, on the ABI of the kernel and on ABI 1, a child
writes, reads and renames in its folder, and is refused a read and a
write outside, a signal to its parent, a Unix socket, `io_uring` and a
call of the 32-bit table, but makes a socket of the network and a pair
of Unix sockets; the death signal and SIGTERM still end it, and no
descriptor of the ruleset leaks. A rule made for ABI 9 loads on a
kernel before it. The probe runs in a helper under a filter of its own
that stands for a container: a refusal of the question with `ENOSYS` or
`EPERM`, and a kill of the asking process, give no Landlock, and the
helper lives on; a refusal of `landlock_restrict_self` or of `seccomp`
names that step. A kernel without Landlock passes these checks with a
line that says that they did not run, and one before ABI 9 the check of
its right of Unix sockets. `Managed.ConfineSpec` checks the rule, the
loader that an ELF header names, the libraries that a loader lists, and
the lines. The parent that a kill ends is the spec program itself, run
again with one case. `Managed.WalletNodeSpec` runs the node of wallet
mode with the fake node: the node of an earlier start stopped and
started again, the node of a whole index left alone, and the node ended
by a kill of its indexer, where the node of a whole index outlives it
and is taken over. With the `bitcoind` of the `PATH` on regtest, it
reads a node pruned by hand, gets "not yet" for a prune of a short
chain, and turns the network off.

## The cost of each question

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
| Unspent outputs of an address | 1, then 2 for each run of transactions near each other; from a height, 1 more for each step of a search | The record, then for the transactions of the page their ids in `ids.dat` and their records in `txs.dat`, which say where the outputs of each start among those of its block: one read of each file for a run of numbers near each other, as for a listing. The record gives the amount and the place of each output; the script is the one of the address asked. No transaction is read from the node's files, since 2026-12-05. An offset is passed over with no read: the record gives the transaction of each output, and the offset leaves out whole transactions by their counts. A start at a height or a transaction is found by a search of the unspent outputs, which the record keeps by falling transaction number: none when it falls in the 4,096 bytes that the first read took, else each step reads 256 outputs, 4,096 bytes, and halves the outputs left, 14 steps at most for 2.2 million outputs |
| Raw transaction by id | 3 | `txids`, `txs.dat`, the `blk` file. The scanner kernel checks the bytes of the transaction and hashes them, with nothing decoded, and the id is compared with the id asked |
| Full transaction by id | 6, then 1 for each run of spenders near each other | The 3 reads above, the records of its group of undo entries in `undo-groups.dat` and the group in the `rev` file (none for a coinbase), its part of `spenders.dat`, which names the input of each spender; then the ids of the spenders in `ids.dat`. Nothing of a spender is read, since 2026-12-05 |
| Transactions of a block | 3, then 1 for each run of spenders outside the block near each other | The block, its undo record, its part of `spenders.dat`, then the ids of the spenders outside the block in `ids.dat` |
| Best block, block at a height, latest blocks | 2 for each block, 3 with the ids | The table of blocks is in memory, but haskoin-store gives the id of the coinbase: `txs.dat` and the start of the block. The ids of all its transactions are one read of `ids.dat`, and the id of the coinbase, hashed, is compared with its record |

### Measured

Step 3 measured each question on mainnet with `bench/Answers.hs`, on the
index at height 978,084 (95 GB): 24 cores, 60 GB of memory, a drive of
flash. The smallest machine is a scope of 8 GB and 4 cores of the same
machine (`systemd-run --scope -p MemoryMax=8G`, `taskset -c 0-3`, `+RTS
-N4`), and the table gives its times. Cold: the pages of every file of
the index and of the node are dropped from the cache of the system before
each measure. Warm: the same run again.

| Question | Cold | Warm |
|---|---|---|
| Open the index | 0.6 to 0.75 s | 0.6 to 0.72 s |
| Best block | 0.3 ms | 0.2 ms |
| 100 latest blocks | 2.0 ms | 2.1 ms |
| 100 blocks at random heights | 1.2 ms | 1.3 ms |
| Transactions of a block of about 5,000 transactions (978,079 to 978,084) | 34 to 47 ms | 28 to 55 ms |
| One raw transaction: median, and the slowest of 100 | 0.74 ms, 1.7 ms | 0.03 ms, 0.17 ms |
| 100 raw transactions at once | 2.6 ms | 0.6 ms |
| One full transaction: median, and the slowest of 100 | 2.0 ms, 3.4 ms | 0.36 ms, 1.4 ms |
| 100 full transactions at once | 25 ms | 20 ms |
| A wallet of 5,000 addresses, 500 of them paid 20 times at most: the balances, by 100 | 38 ms | 18 ms |
| The newest 100 transactions of each paid address, 100 addresses at once: 1,879 transactions | 49 ms | 43 ms |
| 1,000 of these transactions in full, by 100 | 600 ms | 588 ms |
| The unspent outputs of the 5,000 addresses, by 100 | 44 ms | 20 ms |
| The busiest address, a script of pay to anchor with 8,298,196 transactions and no unspent output: its balance | 0.9 ms | 0.2 ms |
| Its newest 100 transactions | 1.2 ms | 1.3 ms |
| 100 of its transactions after the first 50,000 | 1.6 ms | 1.4 ms |
| Its newest 200,000 transactions, the largest page of haskoin-store | 0.94 s | 1.04 s |
| The largest record, 3,700,928 transactions and 1,533,184 unspent outputs: its balance | 0.7 ms | 0.1 ms |
| Its newest 100 transactions | 4.1 ms | 2.4 ms |
| Its newest 100 unspent outputs, since 2026-12-05 (before: 3.7 to 3.9 ms, and 1.6 ms) | 1.1 to 1.2 ms | 0.24 to 0.25 ms |
| Its newest 10,000 unspent outputs, since 2026-12-05 (before: 77 to 81 ms, and 39 ms) | 44 to 45 ms | 13 to 24 ms |
| 100 of its unspent outputs from height 800,000 or 950,000, since 2026-12-04 (before: 35 to 37 ms, and 16 to 17 ms) | 1.5 to 1.8 ms | 0.42 to 0.43 ms |
| Its newest 200,000 transactions | 1.36 s | 1.21 s |
| Its newest 200,000 unspent outputs, since 2026-12-05 (before: 1.37 to 1.46 s, and 0.76 to 0.82 s) | 0.31 to 0.34 s | 0.23 to 0.24 s |
| All its 1,533,184 unspent outputs, since 2026-12-05 (before: 9.8 to 10.0 s, and 6.1 to 9.9 s) | 1.6 s | 1.2 to 1.5 s |

The load average was 0.2 to 0.6 before each run, but 3.8 before the
last one, just after the run before it.

The open index holds 498 MB of live data: the table of blocks, its
hashes and their index, and the two tables of first keys. It is 556 MB
resident. The warm runs of the questions of a sync stayed under 0.75 GB,
and the pages of 200,000 items under 0.95 GB. The cold runs reached
1.05 GB, with the drops of the cache that the benchmark makes between
the questions. All the unspent outputs of the largest record took 2.1
to 2.7 GB, with 1.0 to 1.2 GB of live data; since 2026-12-05, 1.9 to 2.0
GB, with 0.82 GB, as they are taken a run of transactions at a time
(`unspentsOf`). Its newest 200,000 unspent outputs reached 1.06 to 1.14
GB before and 1.09 to 1.10 GB since, with 0.50 to 0.57 GB of live data
before and 0.55 to 0.56 GB since: the answer itself is most of what the
page adds to the open index. The estimate of 10,000 reads in well under a second for the
balances of a wallet holds: 5,000 balances took 38 ms with nothing
cached. The slowest full transactions were payouts of 4,000 outputs: each
had about 2,500 spenders to read, 60 to 130 ms. Since 2026-12-05 no
spender is read ("The walk of a spender to its input", below).

**The undo data of a full transaction.** A full transaction reads the
undo record of its block, 248 kB on average in the last weeks of
mainnet, checks its checksum, and steps over the entries of the
transactions before it to reach its own. Since 2026-12-01 a loop on the
bytes steps over them (`Node.UndoFiles.storedOutputsOf`), where the
decoder of the whole record (`decodeStored`) made values of the heap for
each number. Each way was timed in turn, A B B A, on the same index, in
the same scope of 4 cores and 8 GB, with the nodes stopped and nothing
else running, at a load average of 1.5 to 1.9:

| Measure | Decoder | Loop on the bytes |
|---|---|---|
| Step to the middle entry, 300 blocks of the last weeks, in memory | 405 and 426 µs | 106 and 104 µs |
| One full transaction, warm: median of 100 | 0.33 and 0.30 ms | 0.16 and 0.15 ms |
| 100 full transactions at once, warm | 19.8 and 19.7 ms | 13.8 and 13.9 ms |
| 1,000 transactions of the wallet in full, by 100, warm | 233 and 235 ms | 212 and 219 ms |
| One full transaction, cold: median of 100 | 2.11 and 2.00 ms | 1.64 and 1.88 ms |
| 100 full transactions at once, cold | 25.7 and 26.1 ms | 20.1 and 19.4 ms |
| 1,000 transactions of the wallet in full, by 100, cold | 350 and 351 ms | 325 and 327 ms |

Both ways give the same entries: all 1,669,654 entries of 300 blocks of
the last weeks and of 300 blocks spread over the chain. The loop takes
as long as the same loop in C. Most of its time is the first pass over
the bytes: the same record stepped over again and again takes 23 µs. The
transactions of a block, which decode the whole record, take the same
time as before (26 to 36 ms).

**The groups of undo entries.** Since 2026-12-02 a settled full
transaction reads its group of undo entries, not the whole undo data of
its block ("The settled files"). The size K of a group was chosen on
mainnet at height 978,084: a file of groups was written for each K by a
throwaway program from the node's files, beside the files of the index,
and each was timed in the scope of 4 cores and 8 GB, with the nodes
stopped, at a load average of 0.7 to 1.9. The part that K changes, from
the place of the undo data of the block to the entry decoded, was timed
alone on 5,000 random settled transactions that are not a coinbase,
first with the pages of the node's files and of the index dropped, then
again; three sets of transactions, each K twice:

| K | Groups | File | Warm: median | Warm: 99th percentile | Cold: median |
|---|---|---|---|---|---|
| 1 | 1,487,929,504 | 11.90 GB | 8.1 to 8.4 µs | 13.3 to 13.6 µs | 132 to 133 µs |
| 8 | 186,386,280 | 1.49 GB | 8.3 to 8.9 µs | 14.6 to 16.1 µs | 125 to 128 µs |
| 16 | 93,419,019 | 747 MB | 8.4 to 9.0 µs | 16.0 to 18.6 µs | 126 to 130 µs |
| 32 | 46,942,982 | 376 MB | 9.1 to 9.3 µs | 19.8 to 22.9 µs | 128 to 130 µs |
| 64 | 23,709,097 | 190 MB | 10.0 µs | 26 µs | 132 µs |
| 128 | 12,096,999 | 97 MB | 11.3 to 11.6 µs | 33 to 35 µs | 140 µs |
| 256 | 6,299,788 | 50 MB | 14.2 to 14.4 µs | 67 to 70 µs | 156 to 157 µs |
| the whole undo data | | | 100 µs | 285 to 294 µs | 505 to 530 µs |

K = 16 is the smallest file whose time stays within the noise of K = 1:
its warm median is within the spread of two runs of the same K (0.4 µs),
and it is faster cold. K = 32 is 0.9 µs slower warm with every set of
transactions. On the questions of the bench (`answers`), each K from 1 to
256 gave the same times, within the spread of its runs: a full
transaction is 60 to 70 µs warm, and 1.2 to 1.8 ms cold. These runs
came before a trim of the drive, the next ones after it.

The program before, on the index that it built, against this one, on
the index that it built at the same height, in turn, A B B A, with the
nodes stopped, after a trim of the drive. The questions are those of the
table above, each run on three sets of 100 transactions; the load
average was 0.8 to 1.4 before each run:

| Measure | Before | With the groups |
|---|---|---|
| 4 cores and 8 GB: one full transaction, warm, median | 0.15 to 0.17 ms | 0.06 to 0.07 ms |
| 4 cores and 8 GB: 100 full transactions at once, warm | 8.8 to 14.0 ms | 5.3 to 9.7 ms |
| 4 cores and 8 GB: 1,000 transactions of the wallet in full, by 100, warm | 313 and 317 ms | 291 and 296 ms |
| 4 cores and 8 GB: one full transaction, cold, median | 1.67 to 1.86 ms | 1.46 to 1.71 ms |
| 4 cores and 8 GB: 100 full transactions at once, cold | 15.3 to 19.8 ms | 10.3 to 15.2 ms |
| 4 cores and 8 GB: 1,000 transactions of the wallet in full, by 100, cold | 317 and 319 ms | 294 and 297 ms |
| 24 cores: one full transaction, warm, median | 0.20 to 0.30 ms | 0.09 to 0.15 ms, and 0.52 ms once |
| 24 cores: 100 full transactions at once, warm | 15.5 to 20.4 ms | 5.3 to 10.7 ms |
| 24 cores: 1,000 transactions of the wallet in full, by 100, warm | 171 and 175 ms | 164 and 167 ms |
| 24 cores: one full transaction, cold, median | 1.01 to 1.23 ms | 0.82 to 1.14 ms |
| 24 cores: 100 full transactions at once, cold | 8.9 to 22.7 ms | 5.7 to 9.5 ms |
| 24 cores: 1,000 transactions of the wallet in full, by 100, cold | 184 and 196 ms | 170 and 180 ms |

The open index holds 4 MB more, 502.2 MB of live data: the number of
the first group of each block. Both programs gave the same answers, byte
for byte, for the 176,693 transactions of 226 blocks with their 196,787
spenders, and for 60,000 transactions at random with theirs. The blocks
are blocks of two transactions chosen at random, the largest blocks of
the chain, blocks whose entries fill their last group of 8, 16, 32 or 64
entries or leave one entry in it, blocks of 2009 and 2010, and the last
10.

**With the tip layer joined.** The same questions on index A, opened by
a follower with a tip layer of 100 blocks (`answers --follow`), on 4 cores
and 8 GB, at a load average of 2.6 to 2.9, against the index alone just
before:

| Question | Tip layer joined | Index alone |
|---|---|---|
| Transactions of each of the 6 newest blocks | 21 to 34 ms, and 0.1 ms for one | 28 to 43 ms |
| One raw transaction: median, and the slowest of 100 | 0.02 ms, 0.18 ms | 0.17 ms, 0.51 ms |
| 100 full transactions at once | 28 ms | 19 ms |
| A wallet of 5,000 addresses: the balances, by 100 | 36 ms | 34 ms |
| The newest 100 transactions of each paid address, 100 at once | 42 ms | 43 ms |
| 1,000 of these transactions in full, by 100 | 299 ms | 307 ms |
| Their unspent outputs, by 100 addresses | 28 ms | 26 ms |

With the tip layer, the 6 newest blocks are blocks of the tip layer, and
the random transactions are drawn from both layers. A first measure gave
150 ms for some blocks of the tip layer: the spenders of their outputs
were found one by one in a list, which one walk of both lists replaced.
The start of the follower leaves the program at 1.8 GB resident, and the
index alone at 0.56 GB.

**Reads at a place against a file mapped in memory.** 20,000 reads of
4 kB at random places of the address file, 49 GB, with nothing cached,
on 24 cores at a load average of 0.4:

| Threads | `pread` | `mmap` |
|---|---|---|
| 1 | 15,400 reads a second, median 0.061 ms | 5,100 reads a second, median 0.185 ms |
| 4 | 53,000 reads a second | 18,600 reads a second |
| 32 | 349,000 reads a second | 32,500 reads a second |

The mapped file read 64 kB for each page that it touched: 1.24 GB
resident for 20,000 reads, and 26 MB with `pread`. From the cache, both
take less than 10 µs a read. So the index reads with `pread`.

**A gate for all questions.** 100 questions at once of 135 reads each,
13,500 reads of `txs.dat`, on 24 cores at a load average of 1.4 to 2.8:
42 ms with nothing cached and 21 to 28 ms from the cache, with no gate.
A gate of 32 reads at once for the whole index made them slower: 82 to
170 ms with a counter and a queue of waiters, 0.7 to 1.1 s with a `QSem`
of the base library, and 4.3 s with nothing cached with a semaphore of
STM, whose release wakes every waiter. So a question bounds its own reads, and nothing bounds the reads
of all questions together: what serves the questions bounds their count.

**Cores.** The transactions of a block of 5,000 transactions take 30 to
50 ms with 4 cores of the runtime (`-N4`), and 45 to 180 ms with all 24
cores of the same machine (load average 0.5), with any option of the
garbage collector: the
reads are many short calls of the system, and the runtime spends more on
handing them between many cores. Decision 8.

**Reads from memory first, since 2026-12-05.** A question ran its reads
on threads of its own at each level: its items (`inParallel`), the two
halves of a full transaction (`together`), the spenders of each output
and the runs of their ids. On a drive, the reads that wait at once take
little more time than one. From memory, nothing waits, and the threads
only cost: on testnet4, warm, a full transaction took 84 µs of processor
time with them and 43.5 µs without, and 100 of them 7.8 ms against
4.65 ms on 4 threads of 25, for the same JSON. Each read was also a
`safe` call of the system, which hands the core of the runtime over to
another system thread. Now each read asks the system first for its
bytes from the page cache only (`preadv2` with `RWF_NOWAIT`, Linux
4.14), in an `unsafe` call, which never waits (`Haskoin.Indexer.CacheFirst`).
Each part of a question first runs in an attempt, in the thread of its
caller: a read whose bytes are not in memory ends the attempt instead
of waiting. The part that ended, and those after it, which skip their
attempt since the next reads are mostly cold too, then run on threads
of their own, with reads that wait for the drive as before. Warm, a
question starts no thread, but for its items when it has more than 8,
which share the cores, each core with one attempt for all its items: an
attempt costs a few hundred nanoseconds, as much as a small item, and a
page of 200,000 transactions has tens of thousands of them. Cold, the
first part stops at its first read, and the parts then run as they did.
A lone item, such as the one transaction of a question, runs once, with
no attempt: it has no other part to wait with. Two halves about more
than 1,000 transactions, which take milliseconds each, still run at
once on two threads (`togetherFor`): a block, its undo data and its
spenders. A page of an address reads its ids and works out its places
run by run ("A page run by run"). The system
cannot say on tmpfs, which holds its files in memory, and on file
systems that refuse such reads: tmpfs is read as memory, and the others
as a drive.

The program before (6da1727) and after, on testnet4 inside 4 cores, in
turn A B B A, on 2026-12-05: the sync of a wallet got 1,817 answers a
second instead of 1,507 with 1 client, 2,536 instead of 1,978 with 4,
2,428 instead of 1,964 with 16 and 2,422 instead of 1,952 with 64; one
full transaction 14,552 instead of 12,385 with 1 client, 51,409 instead
of 26,057 with 4 and 56,616 instead of 37,751 with 16; 100 full
transactions 574, 654 and 631 instead of 358, 431 and 430; the balances
of 100 addresses 1,532, 2,760 and 2,576 instead of 1,259, 2,249 and
2,300; the newest transactions of an address 13,705, 37,471 and 36,492
instead of 10,509, 22,992 and 25,068; and the unspent outputs of 100
addresses 290, 536 and 518 instead of 235, 362 and 364. The processor
time of an answer that reads the index fell by 11 to 42 %. Beside 2 and 8 clients that ask
pages of 200,000 transactions, light requests at 12,666 a second had a
median of 1.2 to 1.7 ms instead of 7.1 to 8.2, and a 99th percentile
of 29 to 47 ms instead of 63 to 74. The 99th percentile rose where a
request now waits for the others of its core ("Each connection held on
a core"): one transaction with 1 client, 0.24 ms against 0.16, and with
16, 1.67 against 1.30; light requests alone, 0.45 to 0.47 ms against
0.31 to 0.33. Two changes of the same day came after these measures:
the halves about more than 1,000 transactions at once (`togetherFor`),
and a first pass that writes the result of each item at its rank, with
no pass to join the results. At the points measured again, the final
program got as many answers a second or more: 100 full transactions
592, 657 and 634 with 1, 4 and 16 clients; the balances of 100
addresses 1,527 and 2,562 with 1 and 16; their unspent outputs 293 and
527; the sync 1,828 and 2,412 with 1 and 64; the newest transactions of
an address 13,851 and 36,962 with 1 and 16. Beside the pages of 200,000
transactions, the light requests of the final program had a median of
3.2 to 4.4 ms, not 1.2 to 1.7: the halves at once of `togetherFor` kept
every core busy, until a page worked run by run ("A page run by run").
One question at a time, a
page of the 200,000 newest transactions of an address then took
longer than before: 61.4 ms against 56.6 for the busiest address of
testnet4, and 56.5 against 54.3 for another, where a page of 200,000
unspent outputs took 187 ms against 202, and 175 against 181. Run by
run, such a page of transactions takes 48 to 49 ms. On
mainnet inside 4 cores and 8 GB, with the benchmark `answers`, 64
clients got 10,305 to 10,824 single transactions a second instead of
4,752 to 4,946 warm (the final program 10,028 to 10,118 against 5,047
to 8,710), and 4,661 to 5,412 against 4,878 to 5,014 cold, with the
pages of the files dropped first; 165 to 167 questions of 100 transactions instead of 139 to 158
warm, and 95 to 98 against 96 to 107 cold: the same, within the noise
of cold runs. One question at a time costs a little more cold, as each
part first tries memory: one transaction 0.59 to 0.60 ms against 0.51
to 0.54, and the payout of 1,298 spenders 28.3 to 28.7 ms against 26.4
to 26.9, where warm it takes 9.5 ms against 12.9 to 13.2. The page of
the 200,000 newest transactions of the largest record took 82 to 84 ms
against 75 to 76 warm, and 202 to 209 ms against 193 to 198 cold; that
of another address, 45 ms against 42 warm.

**The node's files kept open, since 2026-12-05.** A full transaction
reads 4.3 places of the node's block and undo files on testnet4 and 5.0
on mainnet, and a question of 100 transactions 479 and 551 (counted with
`strace` on the benchmark `answers`). Each read opened its file by its
name, asked its size and closed it. Warm, a read of 300 bytes took 2.6
µs: the name, written with `printf`, 0.7 µs; the opening and the
closing 1.7 µs; the size 0.18 µs; the read 0.45 µs; and a copy to
unmask the bytes 0.12 µs. Now a file is kept open between reads
(`Haskoin.Indexer.Node.OpenFiles`), and its bytes are unmasked where
they were read: 0.45 µs a read, and 0.18 µs for the size. A process may
open only so many files, and a mainnet node has 11,800. A first bound of
1,024 files kept saved only 3 opens of 10 on mainnet, whose questions
read its files at random. So the process raises its limit of open files
to the most that the system allows, as the first build does, and keeps
a quarter of it, up to 65,536: the whole node under the hard limit of
524,288 that most systems give, 256 files where the limit stays at
1,024. When the bound is reached, of 8 kept files drawn at random, the
one read the longest ago that no read uses is let go, and a file in use
is never closed, since the system could give its number to another file
at once. An exact choice looked at every kept file, under the lock, at
nearly every opening: with a bound of 1,024 on mainnet, one client got
91 to 189 questions of 100 transactions a second, and 568 to 580 with 8
files drawn. A read of a kept file takes no lock: it reads the map of the kept files, an evaluated
value, and counts itself among the users of its file in one word,
changed by a compare-and-swap; only a read that opens its file takes a
lock, to change the map. The word of a file let go only falls: a read
that finds it let go, in a map out of date, changes nothing and opens
the file by its name, and the change that takes the last user away
closes the file, once. A first
version changed a map of each stripe of files with
`atomicModifyIORef'` at each read: on testnet4, whose reads go mostly to
its last few files, the sync of a wallet lost 4 to 13 % of its answers
with 4 to 64 clients, with cores idle, though no read waited for the
drive (no read from the cache failed, counted with `strace`). The new
map is a value that the thread which changed the `IORef` evaluates after
the change: pre-empted in between, it left a black hole, on which every
other read of the stripe blocked. A shorter slice of time (`+RTS -V0.001
-C0.001`), a `yield` after each read, and heavy questions on threads of
their own did not remove the loss. The node
only appends to its files, also in a reorganisation, whose blocks go at
the end of the last files: a file kept open reads the bytes that a file
opened again would read, and the size asked at each read covers a file
that grew. A name that names another file, or none, is the one change
that an open file would not see: a node that prunes deletes files, which
the indexer refuses at its start but cannot stop later. So each read
asks the count of names of its file with its size; a file that has none
is let go, and its name is opened again, which fails as before when the
file is gone. A sweep looks at the next 32 files kept, 16 times a second
at most, at a read, and lets go those that have no name, so that no
file that the node deleted stays held on the drive: the 11,800 files of
mainnet within 23 seconds of reads. A first sweep of a sixteenth of the
files once a second cost the read that made it 0.6 to 1.8 ms on mainnet;
32 files cost nothing that shows.

The system holds the descriptors of a process in a table that it makes
twice as large when a descriptor gets a number past its end, at 64, 128,
256 and so on, and in a process of several threads it then waits until
no processor may still read the old table: 5 to 7 ms at each step on
mainnet, for every thread that opens a file meanwhile (`strace -T`), and
8 steps to keep the whole node. Against 1bb026e, this made the first
round of the payout of 1,298 spenders 50 to 61 ms where the next rounds
took 21 to 22 cold, and one of the 100 questions of 100 transactions of
one client 6.7 to 7.6 ms where the next slowest took 2.5 to 3.4. So the
table is made large enough for the bound when the files are first kept
(`newOpenFiles`): one wait, of about 8 ms, before the first read.

On testnet4 inside 4 cores, warm, in turn A B B A against a3b2c9a
(2026-12-05), whose full transactions read their spenders in the index
and no longer in the node's files: one full transaction gets 22,855
answers a second instead of 18,531 with 1 client, 89,237 instead of
65,852 with 4 and 110,843 instead of 80,324 with 16; 100 of them 966
instead of 795, 1,507 instead of 1,021 and 1,308 instead of 923; the
sync of a wallet 3,046 instead of 2,909, 6,275 instead of 5,318 and
5,379 instead of 4,749: 5 to 48 % more, for 12 to 32 % less processor
time an answer, with the same bytes. One measure is worse: a single
client that asks one transaction at a time waits 0.233 ms at its 99th
centile instead of 0.216, though its median is 24 % shorter. Against
1bb026e, where it waited 0.285 ms instead of 0.232, a request switched
threads 1.4 times instead of 4.6, and the idle cores entered their
deepest sleep more often, from which a core wakes more slowly: a likely
cause, not a proven one. The server keeps the 190 files of the node open
beside its own, 223 descriptors instead of 35 against 1bb026e, and has 1
to 11 MiB more resident memory than a3b2c9a, of 138 to 193.

A first measure without a lock, whose word of users changed by an
atomic addition, gave the sync 23 to 41 % more with 1 to 64 clients
against d7b3b10: the compare-and-swap that replaced the addition costs
nothing that shows. The first version, with its stripes, kept the same
files: on testnet4 a full transaction opened 0.01 files instead of 4.3,
and 100 of them 0.01 instead of 479. On mainnet, where a server that has
read every file once opens none, the second thousand of 2,000 random
transactions still opened 1.9 files each, the first reads of their
files, and 100 transactions 11 of their 553 reads.

On mainnet inside 4 cores and 8 GB, in turn A B B A against a3b2c9a,
each run a new process that opens each file at its first read: 64
clients get 100 transactions 9 % more answers cold (271 and 273 a second
instead of 249 and 249) and 31 % more warm (1,314 and 1,300 instead of
993 and 999), and single transactions 6 % more cold (26,600 and 26,556
instead of 25,035 and 24,989) and 11 % more warm (105,036 and 126,637
instead of 110,080 and 98,365); one client gets 100 transactions 4 %
more cold and 11 % more warm (1,104 and 1,097 instead of 991 and 998),
and single transactions 9 % more warm and as many cold, within the
noise. No 99th centile is longer than the spread of a3b2c9a's own runs.
The payout, which reads two places of the node's files now, takes as
long as before, 1.5 and 2.1 ms warm and 5.1 to 5.8 cold at the median
for both. Against 1bb026e, whose full transactions
read their spenders in the node's files, the gains were larger: 11 to
44 % with 64 clients, and the payout took 5.9 to 6.2 ms instead of 7.3
to 7.6 warm. A process held up to 11,814 descriptors, the whole node,
for a peak resident memory no higher than before: 1,489 and 1,495 MiB
instead of 1,598 and 1,601 with 64 clients and 100 transactions cold.

A read that opens its file takes the lock of the map only when no other
read holds it, else it reads through its own descriptor and closes it.
A version that waited for the lock made 64 clients that ask single
transactions wait 10 to 14 ms at their 99th centile in 10 runs of 13,
instead of 0.2 to 11, in runs of 0.4 s in which the process opens the
11,650 files of the node; 0.1 to 1.3 ms in the 4 runs since. A thread
woken from an `MVar` runs only when the thread that runs on its core
stops, and these threads stopped seldom: a read of a kept file makes no
call that hands the core over, where each read of a3b2c9a unmasked its
bytes in a `safe` call. In the eventlog, the threads blocked on an
`MVar` 8,414 times instead of 4,462, for 18 ms at the 99th centile; 4,610
times since.

**The answers that read the table of ids, since 2026-12-04.** The history
of an address takes the id of each transaction from the table of ids,
with one read for each run of numbers near each other (`idsOf` of
`Haskoin.Indexer.Settled.Txs`), and its place from the table of blocks in
memory: no transaction is read. A block with every id reads the table
once, beside its coinbase, and no longer reads the block whole. Of each
spender of an output, the id comes from the table, and the inputs are
walked in its bytes with nothing decoded and no hash. Three more changes
came with these, each timed apart and kept because it was faster: the
workers that run the reads of a question take their items from a
counter that one instruction of the processor adds to, and write each
result at its place in an array (`pooled`), where a list in a mutable
reference and a map took 373 ms for 200,000 items that do nothing, and
the array 26 ms; the search of the table of blocks for the block of a
transaction reads the numbers from the bytes, with no decoder, which
took the page of 200,000 transactions below from 115 to 116 ms to 99
ms; and a page of a history works out the places of its transactions on
one thread while the ids are read on others, 73 to 76 ms against 93 to
99 ms.

The program before (57837b5) and after, on the index at height 978,084,
in turn A B B A, with the nodes stopped: medians in milliseconds, of 11
rounds warm and of 5 rounds cold, the pages of the index and of the
node's files dropped before each cold round. A cell gives the two runs
of each program. The load average was 1.4 to 3.5 before the warm runs on
4 cores, and 3.3 to 13.7 before the others: the cold runs raise it
themselves, with the threads that decrypt the drive.

| 4 cores and 8 GB | Warm, before | Warm, after | Cold, before | Cold, after |
|---|---|---|---|---|
| The largest record, 3,700,928 transactions: its newest 100 transactions | 1.89 and 2.03 | 0.06 and 0.06 | 3.49 and 3.35 | 0.62 and 0.53 |
| Its newest 200,000 transactions | 1,164 and 1,156 | 77.6 and 76.0 | 1,366 and 1,355 | 194 and 194 |
| Its newest 200,000 unspent outputs | 1,352 and 1,353 | 742 and 737 | 1,573 and 1,558 | 1,360 and 1,355 |
| The busiest address, 8,298,196 transactions: its newest 100 | 0.40 and 0.42 | 0.05 and 0.05 | 1.17 and 0.97 | 0.28 and 0.85 |
| Its newest 200,000 transactions | 1,041 and 1,039 | 40.9 and 40.7 | 1,096 and 1,027 | 45.6 and 48.0 |
| The block with the most transactions, 12,239 at height 367,853, with every id | 3.27 and 3.24 | 1.40 and 1.23 | 4.38 and 4.01 | 1.94 and 1.98 |
| A payout of 2,128 outputs, 2,013 of them spent by 1,298 transactions of 56 MB, in full | 51.1 and 51.9 | 12.6 and 12.5 | 72.9 and 73.3 | 25.8 and 25.3 |

| 24 cores | Warm, before | Warm, after | Cold, before | Cold, after |
|---|---|---|---|---|
| The largest record: its newest 100 transactions | 3.57 and 3.75 | 0.18 and 0.06 | 3.33 and 4.91 | 0.36 and 0.84 |
| Its newest 200,000 transactions | 782 and 785 | 129 and 122 | 1,131 and 1,134 | 206 and 207 |
| Its newest 200,000 unspent outputs | 1,057 and 891 | 671 and 676 | 1,512 and 1,503 | 1,290 and 1,291 |
| The busiest address: its newest 100 | 1.02 and 1.16 | 0.32 and 0.19 | 1.68 and 1.17 | 0.32 and 0.33 |
| Its newest 200,000 transactions | 770 and 750 | 68.3 and 70.3 | 643 and 648 | 64.8 and 69.4 |
| The block of 12,239 transactions, with every id | 3.68 and 3.44 | 2.12 and 2.28 | 4.41 and 4.01 | 2.11 and 2.24 |
| The payout, in full | 48.2 and 39.5 | 10.2 and 11.5 | 36.3 and 37.8 | 21.0 and 20.7 |

What is left of a page of 200,000 transactions of the largest record, on
4 cores and warm, timed apart: the places of its transactions, which lie
in 41,253 blocks, 39 to 51 ms on one thread, and the reads of the table,
46,155 reads of 837,855 records, 36 ms. With 24 cores, the page is
slower than with 4, as decision 8 found for the reads of a block. Of the
payout, the ids of its spenders take 0.4 ms, the reads of their 56 MB
5.3 ms and the walk of their inputs 1.8 ms; read, decoded and hashed,
they took 46 ms and 163 ms of processor time. The unspent outputs still
read each transaction, whose hash is 3% of their time, and are faster
from the change of the workers alone.

Tried and dropped: a read of the first 4 kB of each spender, then of
the rest when its inputs go on, which took 11.9 ms against 9.8 to 10.4
warm, and 23.1 to 23.8 ms against 20.4 to 20.7 cold: 873 of the 960
spenders of the payout over 4 kB have inputs past 4 kB. A decoder for
all the records of a run, where only the records asked are now decoded:
256 ms against 133 ms for the page, before the change of the workers. A
read for each id: 72 ms, against 47 ms for runs of numbers that follow
each other, and 34 to 37 ms with gaps of 8 to 512 records.

The most live data, sampled at each 5% of growth of the heap (`+RTS
-F1.05`), was 539 to 540 MB with the page of 200,000 transactions before
and after, of which 502 MB is the open index. The page allocates 1.8 GB
instead of 9.6 GB, and the program stays at 631 to 633 MB resident
instead of 655 MB. The answers have the same bytes: the 2,355 answers of
the regtest chain (`RegtestAnswers.everyAnswer`), on the settled index
and through a tip layer of 40 blocks, before and after; and against
haskoin-store on the chain of `bench/check/store_compare.py`, 56,035
requests with 4,847 differences of known causes, none new, as with the
program before.

**The walk of a spender to its input, 2026-12-05.** Until `spenders.dat`
held the index of the input (below), a full transaction read the bytes
of each spender of an output and walked its inputs for the one that
spends the output (`inputsSpending` of `Haskoin.Indexer.Settled.Txs`,
now gone). The walk made a list of the outpoints of all the inputs,
then looked each up in a map of the bytes of the outputs asked. A
second walk read the outpoint of each input in place, looked
it up in a map of the outpoints not found yet only when one of them had
its index, and stopped at the input that spends the last one: of the
spenders of 2,000 transactions at random heights of mainnet, half end
the walk by byte 184, where half have 665 bytes. One transaction at a
time on one thread, with the files in memory, the walk of its spenders
takes 1.6 µs and 1.9 kB instead of 7.1 µs and 66 kB on that sample,
0.65 µs instead of 2.9 on 2,000 recent transactions of mainnet, and
0.47 µs instead of 1.5 on 5,000 of testnet4. The whole answer of one
transaction, its JSON included, takes 58.2 to 59.0 µs instead of 63.7
to 66.6 on the first sample, 42.2 to 42.3 instead of 44.4 to 45.8 on
the second, and 41.8 instead of 42.9 to 43.0 on testnet4, and allocates
214 kB instead of 278, 154 instead of 183, and 158 instead of 175. The
payout of 1,298 spenders takes 7.1 to 7.2 ms instead of 9.0 to 9.5
warm (`answers ... time`, 4 cores and 8 GB), and, measured with the
first version below, 25.2 to 25.6 ms instead of 28.9 to 29.6 cold. A
transaction of testnet4 with 7,607 outputs, spent by 176 transactions
of 15 MB, takes 22.9 ms instead of 30.5 to 30.8 for its whole answer.
A first version scanned the list of the outpoints left at each input:
34.2 to 34.4 ms for that transaction (16.2 ms instead of 15.2 through
HTTP), and 26 ms for a spender asked for each of its 1,466 to 5,569
inputs, where the map takes 0.76 ms and the old walk 1.2.

Under load on testnet4, inside 4 cores and 8 GiB, the walk that scanned
the list, which the probe times about as the map on the samples above, made
the sync of a wallet get 1,870 answers a second instead of 1,824 to
1,833 with 1 client, 2,785 to 2,788 instead of 2,539 to 2,551 with 4,
and 2,620 to 2,624 instead of 2,424 to 2,431 with 16, at 4 to 8% less
processor time an answer; one transaction 1 to 3% more, and 100
transactions 0 to 4% more. Cold, a transaction costs its reads, and the
gates of `answers` on mainnet showed no difference beyond the drift of
the drive. The answers have the same bytes on testnet4, before and
after: 5,000 requests of one transaction, 1,000 of 100, 13,130 of the
sync and 1,000 of the transactions of a block, 8.0 GB; and both walks
find the same inputs in the 14,276 spenders of the three samples.

What was left of a spender, with the files in memory, was mostly its
read: 7.1 µs for the 1.6 spenders of a recent transaction, of which a
read of their first kilobyte alone took 4.4 µs, the cost of a read and
not of its bytes. Since 2026-12-05 `spenders.dat` holds the index of the
input that spends each output ("Why the file of spenders holds the index
of the input"), and an answer reads nothing of a spender: neither its
record in `txs.dat`, nor its bytes, nor its inputs. One transaction at a
time on one thread, with the files in memory, in turn A B B A:

| | Before | After |
|---|---|---|
| Testnet4, 5,000 transactions: the spenders | 12.1 to 12.5 µs | 1.4 to 1.8 µs |
| A full transaction | 18.4 to 19.1 µs | 7.4 to 7.7 µs |
| The whole answer with its JSON | 42.3 to 43.2 µs, 158 kB allocated | 31.0 to 32.0 µs, 112 kB |
| Mainnet, 2,000 recent transactions: the spenders | 12.2 to 13.1 µs | 1.4 to 1.7 µs |
| A full transaction | 18.3 to 19.5 µs | 7.4 to 7.6 µs |
| The whole answer with its JSON | 41.5 to 43.5 µs, 154 kB | 30.2 to 31.9 µs, 97 kB |
| Mainnet, 2,000 at random heights: the spenders | 22.1 to 22.4 µs | 1.9 to 2.5 µs |
| A full transaction | 30.8 to 31.4 µs | 9.0 to 10.9 µs |
| The whole answer with its JSON | 56.5 to 57.9 µs, 214 kB | 37.2 to 38.3 µs, 105 kB |

With the pages of the files dropped before each transaction, each asked
once, half of them for a full transaction and half for the whole answer,
100 or 200 of each: a full transaction takes 144 to 146 µs instead of
254 to 271 at the median on testnet4, 147 to 155 instead of 256 to 273
on the recent transactions of mainnet, and 232 to 298 instead of 267 to
377 on those at random heights; the whole answer 357 to 366 µs instead
of 396 to 407 on testnet4 and 373 to 387 instead of 396 to 441 on the
recent transactions of mainnet. At random heights the drive drifted
more than the change: 472 to 641 µs instead of 396 to 661, where the
two runs of the code before differ by 265 µs. The transaction of
testnet4 with 7,607 outputs, spent by 176 transactions of 15 MB, takes
7.7 to 8.6 ms instead of 12.3 to 12.8 for its whole answer, and 2.0 to
2.2 ms instead of 8.1 to 8.3 for the full transaction; 9.4 to 10.2 ms
instead of 24.0 to 27.8 for its whole answer with its pages dropped.

On mainnet, with the benchmark `answers` inside 4 cores and 8 GB, on two
indexes at height 978,084, one of each layout, in turn A B B A: the
payout of 1,298 spenders takes 1.74 to 1.77 ms instead of 7.21 to 7.26
warm, and 5.37 to 5.39 ms instead of 24.7 to 24.9 with the pages
dropped. In the warm runs, which follow the first run of each program on
the same questions: one client gets 23,153 single transactions a second
instead of 16,038, and 949 questions of 100 transactions instead of 493;
64 clients 11,764 single transactions instead of 10,710, and 320
questions of 100 instead of 78. With the pages dropped before each run,
one client gets 245 questions of 100 a second instead of 120 to 122, and
64 clients 139 to 142 instead of 61 to 68; single transactions stay
within the noise of the drive, 1,704 to 1,926 a second instead of 1,662
to 1,730 for one client. The answers of 20,000 transactions at random
are the same bytes on both indexes.

Through HTTP on testnet4, the program inside 4 cores and 8 GiB, in turn
A B B A, answers a second before and after, and the processor time of
one answer:

| Requests | 1 client | 4 clients | 16 clients | Processor time |
|---|---|---|---|---|
| One transaction | 14,820 to 14,930, now 18,441 to 18,449 | 52,075 to 52,515, now 64,049 to 64,172 | 58,996 to 59,253, now 76,818 to 77,061 | 0.062 to 0.069 ms, now 0.048 to 0.055 |
| 100 transactions | 586 to 617, now 762 to 773 | 691 to 693, now 960 to 961 | 647 to 648, now 874 to 877 | 4.3 to 4.9 ms, now 3.2 to 3.6 |
| The sync of a wallet | 1,898 to 1,900, now 2,826 to 2,827 | 2,783 to 2,787, now 5,099 to 5,103 | 2,618 to 2,633, now 4,538 to 4,567 | 1.18 to 1.22 ms, now 0.63 to 0.65 |
| The transactions of a block | 25.0 to 25.1, now 28.3 | 56.7 to 57.0, now 75.8 to 76.1 | 51.2 to 51.7, now 65.4 to 66.6 | 50.7 to 54.9 ms, now 38.5 to 41.2 |

The answers have the same bytes before and after: 5,000 requests of one
transaction, 1,000 of 100, 13,130 of the sync and 1,000 of the
transactions of a block, 8.0 GB; and against haskoin-store on the chain
of `bench/check/store_compare.py`, 56,035 requests, none with a new
difference.

### Through HTTP

The same questions, asked of the program `haskoin-indexer` (a release
build) with curl by `bench/http_load.py`, on the same index, at a load
average of 2.1 to 2.8: a node of the user ran on the machine. The server
ran in the scope of 4 cores and 8 GB, with its default of 4 cores; curl
ran outside it. A time is the one that curl gives for each request, from
its start to the end of its answer: their sum for requests one after the
other on one connection, and the longest for requests at once. Cold:
the pages are dropped before each measure, not before each request. The
columns of the library repeat the table above as it was then: the
unspent outputs take less time since 2026-12-05.

| Question | Library, cold | HTTP, cold | Library, warm | HTTP, warm |
|---|---|---|---|---|
| A path that no route has: 404 | | 0.7 ms | | 0.6 ms |
| Best block | 0.3 ms | 1.4 ms | 0.2 ms | 0.5 ms |
| 100 latest blocks | 2.0 ms | 2.6 ms | 2.1 ms | 2.1 ms |
| 100 blocks at random heights | 1.2 ms | 3.3 ms | 1.3 ms | 1.3 ms |
| Transactions of a block of 4,448 to 7,732 transactions (978,079 to 978,084): 6.9 to 8.3 MB of JSON | 34 to 47 ms | 80 to 103 ms | 28 to 55 ms | 80 to 109 ms |
| 100 raw transactions at once | 2.6 ms | 4.6 ms | 0.6 ms | 3.3 ms |
| 100 full transactions at once | 25 ms | 32 ms | 20 ms | 17 ms |
| One raw transaction, 100 times one after the other | | 43 ms | | 16 to 41 ms |
| One full transaction, 100 times one after the other | | 116 ms | | 57 to 63 ms |
| The wallet of 5,000 addresses: the balances, by 100 | 38 ms | 78 ms | 18 ms | 53 to 56 ms |
| The newest 100 transactions of each of the 500 paid addresses, 100 requests at once: 1,879 transactions | 49 ms | 17 ms | 43 ms | 12 to 15 ms |
| 1,000 of these transactions in full, by 100: 27 MB of JSON | 600 ms | 782 ms | 588 ms | 661 to 755 ms |
| The unspent outputs of the 5,000 addresses, by 100 | 44 ms | 70 ms | 20 ms | 47 ms |
| The busiest address, `bc1pfeessrawgf`: its balance | 0.9 ms | 0.8 ms | 0.2 ms | 0.5 ms |
| Its newest 100 transactions | 1.2 ms | 1.8 ms | 1.3 ms | 1.1 to 1.3 ms |
| 100 of its transactions after the first 50,000 | 1.6 ms | 1.8 ms | 1.4 ms | 0.9 ms |
| Its newest 200,000 transactions: 23.6 MB of JSON | 0.94 s | 1.05 s | 1.04 s | 1.09 to 1.12 s |
| The largest record, `1HckjUpRGcrrRAtFaaCAUaGjsPx9oYmLaZ`: its balance | 0.7 ms | 1.4 ms | 0.1 ms | 1.0 to 1.2 ms |
| Its newest 100 transactions | 4.1 ms | 4.2 ms | 2.4 ms | 4.0 ms |
| Its newest 100 unspent outputs | 3.2 ms | 5.2 ms | 1.9 ms | 2.6 ms |
| Its newest 10,000 unspent outputs: 2.5 MB of JSON | 78 ms | 107 ms | 38 ms | 66 to 87 ms |
| Its newest 200,000 transactions: 23.4 MB of JSON | 1.36 s | 1.46 s | 1.21 s | 1.10 to 1.11 s |
| Its newest 200,000 unspent outputs: 50 MB of JSON | 1.51 s | 2.12 s | 1.08 s | 1.62 to 2.02 s |

So HTTP and JSON add half a millisecond to a request, and about 7 µs
for each address of a request: 35 ms for the balances of the wallet.
They add about 40 ms to the transactions of a block of 6,000, and 0.5 to
0.9 s to 200,000 unspent outputs, but at most 0.1 s to 200,000
transactions. The questions of a sync, the four rows of the wallet, take
under a second. The lists of the paid addresses took less time through
HTTP than in the library; the two do not ask them the same way (500
requests, 100 at once, against groups of 100 in one program), and I have
not looked further.

The server held 1.16 GB at most through these runs. One batch of the
unspent outputs of the wallet took 0.8 s once, instead of 0.05 s, just
after a burst of large answers (decision 8), while the resident memory
of the server fell from 4.6 to 1.4 GB.

On all 24 cores (`--cores 24`), warm, at a load average of 2.7 to 5.4,
the transactions of a block took 110 to 220 ms and the balances of the
wallet 79 to 90 ms: slower than on 4 cores. The 1,000 full transactions
(575 to 654 ms) and the pages of 200,000 transactions (0.87 to 0.93 s)
were faster. So 4 cores stay the default, and `--cores` serves a machine
that answers large lists most.

The program now answers from the settled files joined with the tip
layer. A short run asked the same questions again, in the same scope, of
the program on an index settled at 978,084 with blocks 978,085 to
978,218 in its tip layer, at a load average of 4 to 7 (a node of the
user built an index of its own). So the 6 latest blocks were blocks of
the tip layer. The program started in 8.3 s, and answered within the
spread of the table above: the four rows of the wallet in 0.73 s warm
and 1.0 s cold, the transactions of a block of the tip layer (1,659 to
3,799 transactions) in 61 to 111 ms, warm or cold, a full transaction
100 times one after the other in 94 ms warm and 150 ms cold, and the
pages of 200,000 items of `1HckjUpRGcrrRAtFaaCAUaGjsPx9oYmLaZ` in 1.2 to
2.1 s. Its largest resident memory was 1.8 GB, most of it from the walk
of the node's files at the start ("Following the chain").

#### The JSON of the indexer

The table above is of the encoders of haskoin-store-data. In them, the
text of the addresses took 70 to 80% of the encoding of the large
answers: 1.6 µs for each address in haskoin-core, which hashes the
checksum of Base58 with `crypton` and divides an `Integer` for its
digits. Since 2026-12-02 the indexer writes the JSON of the large
answers itself (`Haskoin.Indexer.Web.Json`), and the text of the
addresses in Base58 and Bech32 with the SHA-256 of the processor
(`Haskoin.Indexer.Web.AddressText`): 0.36 µs for an address in Base58
and 0.23 µs in Bech32, on the 20,476 addresses of the 6 latest blocks.
The bytes are those of haskoin-store-data: the tests compare them on
generated values of every network, `bench/check/store_compare.py`
against a real haskoin-store, and 739 questions on mainnet gave the
same 349 MB from both encoders: those of the table, the transactions of
71 blocks from the whole chain, 2,000 of them in full, and errors.

The encoders alone, on the same values of mainnet, warm, in one
program that runs both in turn:

| Answer | haskoin-store-data | The indexer |
|---|---|---|
| Transactions of the 6 latest blocks: 37,586 transactions, 46 MB | 315 ms | 49 ms |
| 1,000 full transactions of the wallet: 27 MB | 190 ms | 47 ms |
| Balances of the 5,000 addresses of the wallet | 9.8 ms | 1.1 ms |
| 200,000 unspent outputs of `1HckjUpRGcrrRAtFaaCAUaGjsPx9oYmLaZ`: 50 MB | 464 ms | 84 ms |
| 200,000 transactions of the same address: 23 MB | 39 ms | 11 ms |
| 100 blocks with the ids of their transactions: 8 MB | 4.7 ms | 4.7 ms |

Since 2026-12-05 the unspent outputs of one address in a row share the
string of their address, made once, where each wrote it again. In a
program of the same kind, warm, on 2026-12-05, the 200,000 unspent
outputs of `1HckjUpRGcrrRAtFaaCAUaGjsPx9oYmLaZ` took 23 ms instead of
70 to 74, and allocated 261 MB instead of 502; on testnet4, 200,000
outputs of one address took 29 ms instead of 73 to 74. A page whose
address changes from one output to the next pays the comparison of each
address with the next: 200,000 outputs of 2,000 transactions in turn
took 1.5 to 5.5% longer, 5 to 15 ns an output, in runs where two copies
of one writer differed by up to 7%. Two other ways were slower
on such a page: a grouping of the list into rows, by 11 to 17%, and a
cache of the previous address alone, by 2 to 7%. Through HTTP on
testnet4 inside 4 cores, against the server before the change (A B B A,
2026-12-05), a page of 200,000 unspent outputs of one address took
152 ms instead of 202 at the median with one client, and 16 to 20% less
processor time; a page of 100 of them from a height 10 to 13% less; the
unspent outputs of 100 addresses 1.5 to 2.2% less.

Through HTTP, a server of the routes on the settled files alone (a
program of the measure, with no follower, so that no fold changes the
index between runs) asked the questions of `bench/http_load.py` with
the old encoders and with the new ones, in turn: old, new, new, old,
twice, warm, at a load average of 1.2 to 1.8 on 4 cores, and 0.6 to
4.9 on 24 cores, where the runs raise it themselves. A cell is the
median of the four runs of a side; MB/s is the size of the answer over
its median.

| Question | 4 cores, old | 4 cores, new | 24 cores, old | 24 cores, new |
|---|---|---|---|---|
| The balances of the wallet, by 100 | 55 ms | 45 ms | 95 ms | 76 ms |
| 1,000 of its transactions in full, by 100: 27 MB | 554 ms (49 MB/s) | 414 ms (66 MB/s) | 617 ms (44 MB/s) | 339 ms (81 MB/s) |
| The transactions of a block (978,079 to 978,084): 6.9 to 8.3 MB | 82 to 94 ms | 39 to 53 ms | 160 to 221 ms | 90 to 150 ms |
| 100 blocks at random heights with the ids of their transactions: 10.8 MB | 50 ms | 50 ms | 62 ms | 51 ms |
| `1HckjUpRGcrrRAtFaaCAUaGjsPx9oYmLaZ`: newest 10,000 unspent outputs, 2.5 MB | 63 ms (40 MB/s) | 45 ms (55 MB/s) | 91 ms (28 MB/s) | 63 ms (39 MB/s) |
| Its newest 200,000 unspent outputs: 50 MB | 1.77 s (28 MB/s) | 1.49 s (34 MB/s) | 1.99 s (25 MB/s) | 1.19 s (42 MB/s) |
| Its newest 200,000 transactions: 23 MB | 1.21 s | 1.15 s | 0.87 s | 0.79 s |
| `bc1pfeessrawgf`: newest 200,000 transactions: 24 MB | 1.08 s | 1.06 s | 0.84 s | 0.76 s |

One request asked again and again on one connection, 40 times (20 for
the largest), on the same servers, in turn as above, once each: a cell
gives the median and the 95th percentile of the time of a request, each
the mean of the two runs of a side, and the MB/s of the median.

| Request | 4 cores, old | 4 cores, new | 24 cores, old | 24 cores, new |
|---|---|---|---|---|
| Balances of 100 addresses | 0.9 and 1.3 ms | 0.8 and 1.0 ms | 1.5 and 3.4 ms | 1.1 and 2.9 ms |
| 100 full transactions of the wallet: 1.3 MB | 40 and 46 ms | 34 and 37 ms | 41 and 48 ms | 26 and 37 ms |
| Transactions of block 978,082: 8.3 MB | 88 and 107 ms (95 MB/s) | 53 and 61 ms (158 MB/s) | 215 and 260 ms (39 MB/s) | 153 and 228 ms (54 MB/s) |
| 10,000 unspent outputs of `1HckjUpRGcrrRAtFaaCAUaGjsPx9oYmLaZ`: 2.5 MB | 66 and 84 ms (38 MB/s) | 45 and 66 ms (56 MB/s) | 88 and 97 ms (28 MB/s) | 42 and 49 ms (59 MB/s) |
| 200,000 unspent outputs of the same address: 50 MB | 1.83 and 1.92 s (27 MB/s) | 1.39 and 1.52 s (36 MB/s) | 1.98 and 2.14 s (25 MB/s) | 1.01 and 1.25 s (49 MB/s) |

The other questions of `bench/http_load.py`, small or made of ids, took
the same time with both: haskoin-core already wrote an id at once. The
pages of 200,000 transactions gain little: their time is in the reads,
and their JSON was already the cheapest. The gain of the large answers
is larger on 24 cores than on 4.

The largest resident memory of the server was 1.12 to 1.13 GB with the
old encoders and 1.15 to 1.16 GB with the new ones on 4 cores, and 1.20
to 1.28 GB against 1.17 to 1.19 GB on 24 cores, through the questions
of `bench/http_load.py`; 1.19 to 1.26 GB against 1.25 to 1.26 GB on 4
cores, and 1.31 GB against 1.29 GB on 24 cores, through the repeated
requests. In one run of the questions with the statistics of the
runtime, the new encoders allocated 18% less (38.6 GB against 47.3 GB)
and held 526 MB at most against 537.

#### Against haskoin-store

What does a user of `hw` gain or lose when the indexer answers in the
place of haskoin-store? `bench/check/store_timing.py` asks the same
requests of the indexer and of a real haskoin-store, and times them,
route by route, with small and large inputs. It ran on testnet4 on
2026-12-02, at heights 164,429 to 164,435: haskoin-store 2.0.0 with its
Valkey in one container, synced from the local node (Bitcoin Core 32.1),
and the indexer as a release build. Both had the same limits of items,
which are the defaults of both: 200,000 items, 5,000 full transactions,
an offset of 50,000, and 100 items when a request gives no limit. In the
setting of 4 cores, each server ran on the same 4 performance cores with
8 GB, and curl on 4 other cores. In the setting of 24 cores, each server
had all the cores and 40 GB, and the indexer `--cores 24`. The load
average was 0.9 to 3.9 on 4 cores and 2.5 to 7.1 on 24, where the
servers raise it themselves.

The whole comparison, this timing and the measures under load below,
is one command: `bench/check/store_suite.py` runs every step of it in
order, for one setting of cores and memory, on servers that the user
starts (any servers of `hw`'s routes, by any names): the routes one at a
time, each kind of request under load, a fixed rate, the overload, a
soak, the limits of the load client, and the tables and charts of
`load_report.py`. It starts a server that the overload killed again,
and resumes where it stopped. Its head is the place to start: what must
run before it, each step and why. `--dry-run` prints every command, and
`--quick` tries a setup in minutes. The reports stay outside the
repository.

Each request goes to the two servers in turn, in four series A B B A, one
request at a time on one connection: 40 times, 20 for an answer over
1 MB and 10 over 10 MB. Three requests before each case warm the caches. A cell gives the
median and the 95th percentile, in milliseconds. Both servers were at
the same best block before and after each case, and gave the same bytes
but for `/health`, whose facts are those of each server. The busiest
address, `tb1p0nh8s5aplpeqx83emajqlrmztm6e90ce8kfhdly2galw39ygsx9snwrqzd`,
has 2,227,769 transactions, all unspent.

| Request | Answer | haskoin-store, 4 cores | Indexer, 4 cores | haskoin-store, 24 cores | Indexer, 24 cores |
|---|---|---|---|---|---|
| A path that no route has: 404 | 83 B | 0.04 and 0.41 | 0.03 and 0.34 | 0.13 and 0.40 | 0.18 and 0.52 |
| `/health` | 1,395 B, 978 B | 0.07 and 0.37 | 0.25 and 0.48 | 0.24 and 0.55 | 0.16 and 0.49 |
| `/block/best`, without the ids | 520 B | 0.20 and 0.46 | 0.21 and 0.55 | 0.31 and 0.53 | 0.14 and 0.50 |
| `/block/latest`, 100 blocks, without the ids | 51 kB | 0.74 and 1.0 | 0.62 and 0.78 | 1.4 and 1.8 | 1.0 and 2.5 |
| The same, with the ids | 114 kB | 0.81 and 1.3 | 0.81 and 1.0 | 1.6 and 2.0 | 1.9 and 3.6 |
| `/block/heights`: 1 height, without the ids | 509 B | 0.21 and 0.47 | 0.46 and 0.75 | 0.18 and 0.51 | 0.17 and 0.74 |
| 10 heights | 5,138 B | 0.23 and 0.52 | 0.12 and 0.31 | 0.38 and 0.85 | 0.59 and 1.4 |
| 100 heights | 51 kB | 1.0 and 1.3 | 0.71 and 0.84 | 1.2 and 1.6 | 0.68 and 3.0 |
| 100 heights, with the ids | 257 kB | 1.3 and 1.7 | 1.3 and 1.8 | 1.4 and 1.9 | 1.6 and 3.8 |
| A block of 12,475 transactions, with the ids | 836 kB | 1.7 and 2.3 | 5.8 and 6.4 | 2.5 and 3.5 | 6.4 and 7.8 |
| `/transactions/block`: a block of 1 transaction | 657 B | 0.31 and 0.76 | 0.05 and 0.20 | 0.65 and 1.0 | 0.36 and 0.79 |
| A block of 112 transactions | 492 kB | 3.1 and 3.7 | 1.4 and 1.7 | 3.1 and 5.1 | 2.1 and 3.2 |
| A block of 12,475 transactions | 9.5 MB | 64 and 70 | 60 and 63 | 45 and 48 | 118 and 121 |
| `/transactions`: 1 transaction | 2,575 B | 0.57 and 0.83 | 0.12 and 0.61 | 0.53 and 1.0 | 0.44 and 1.0 |
| 10 transactions | 21 kB | 0.87 and 1.4 | 0.45 and 0.54 | 0.88 and 1.4 | 0.92 and 2.4 |
| 100 transactions | 178 kB | 3.2 and 4.3 | 3.2 and 4.0 | 3.3 and 3.7 | 3.0 and 6.8 |
| 1 transaction of 7,608 inputs and outputs | 1.3 MB | 13 and 16 | 52 and 54 | 26 and 27 | 52 and 58 |
| `/transactions/raw`: 1 transaction | 928 B | 0.55 and 0.83 | 0.43 and 0.70 | 0.53 and 0.86 | 0.41 and 0.70 |
| 10 transactions | 8,743 B | 0.20 and 0.61 | 0.17 and 0.33 | 0.54 and 0.99 | 0.49 and 1.6 |
| 100 transactions | 74 kB | 1.5 and 2.0 | 1.0 and 1.1 | 1.2 and 1.7 | 1.1 and 2.7 |
| 1 transaction of 7,608 inputs and outputs | 198 kB | 1.2 and 1.6 | 2.8 and 3.2 | 0.97 and 1.6 | 4.5 and 5.3 |
| `/address/balances`: 1 used address | 142 B | 0.09 and 0.66 | 0.05 and 0.46 | 0.52 and 0.86 | 0.36 and 0.64 |
| 10 used addresses | 1,379 B | 0.46 and 0.96 | 0.14 and 0.45 | 0.63 and 1.2 | 0.38 and 1.0 |
| 100 used addresses | 14 kB | 1.8 and 3.0 | 0.93 and 1.1 | 1.8 and 2.3 | 1.2 and 2.8 |
| 100 addresses never used | 12 kB | 1.5 and 1.9 | 0.84 and 0.97 | 1.3 and 1.9 | 1.2 and 3.1 |
| `/address/ADDRESS/transactions`: an address of 1 transaction | 117 B | 0.20 and 0.54 | 0.44 and 0.61 | 0.59 and 0.93 | 0.39 and 0.69 |
| An address of 1,000 transactions: the newest 100 | 12 kB | 0.36 and 0.65 | 0.54 and 0.71 | 0.47 and 0.83 | 0.66 and 1.8 |
| The same: all 1,000 | 117 kB | 1.6 and 2.1 | 3.0 and 4.9 | 1.3 and 2.1 | 1.4 and 3.8 |
| `/address/unspent`, all: 1 used address | 297 B | 0.61 and 0.78 | 0.98 and 1.4 | 0.50 and 0.78 | 0.84 and 1.3 |
| 10 used addresses | 4,260 B | 0.85 and 1.1 | 0.77 and 1.1 | 0.76 and 1.2 | 1.4 and 2.7 |
| 100 used addresses | 557 kB | 11 and 13 | 11 and 12 | 10 and 12 | 9.1 and 13 |
| 100 addresses never used | 2 B | 2.1 and 2.4 | 0.93 and 1.1 | 2.3 and 2.8 | 1.2 and 4.3 |
| The busiest address: its newest 100 transactions | 12 kB | 0.41 and 1.0 | 0.49 and 0.68 | 0.54 and 1.0 | 0.64 and 2.3 |
| 100 transactions after the first 50,000 | 12 kB | 22 and 30 | 0.49 and 0.64 | 22 and 27 | 1.0 and 2.2 |
| 100 transactions from height 82,164 | 12 kB | 0.43 and 0.59 | 0.61 and 0.73 | 0.36 and 0.64 | 0.51 and 1.5 |
| 200,000 transactions | 23.2 MB | 231 and 241 | 1,159 and 1,176 | 219 and 222 | 557 and 913 |
| Its newest 100 unspent outputs | 30 kB | 1.1 and 1.4 | 0.68 and 1.1 | 0.96 and 1.3 | 0.58 and 2.4 |
| 100 unspent outputs after the first 50,000 | 30 kB | 28 and 32 | 323 and 358 | 30 and 36 | 182 and 264 |
| 200,000 unspent outputs | 59.4 MB | 835 and 861 | 1,529 and 1,592 | 853 and 880 | 1,252 and 1,386 |
| `POST /transactions`: a transaction that a block holds | 75 B | 0.59 and 0.87 | 0.25 and 0.51 | 0.56 and 0.91 | 0.29 and 0.51 |

A request with a form (`POST`) took the time of its `GET`. A second busy
address, of 783,001 transactions, gave the same picture, but for its
200,000 unspent outputs: 0.86 to 0.93 s on both servers. Below half a
millisecond, a median changes from run to run by more than the gap
between the servers. Above it:

- The indexer is faster on the balances (1.2 to 3 times), on the
  transactions of small and medium blocks (1.5 to 6 times), on the unspent
  outputs of addresses never used, and on 100 transactions of an address
  after an offset of 50,000: 0.5 ms against 22 ms, which haskoin-store
  spends to pass the offset.
- haskoin-store is faster where it keeps what the indexer works out:
  - The pages of 200,000 transactions: 0.23 s against 1.2 s on 4 cores.
    The indexer finds the id of each transaction from its number, in
    `txs.dat` and the block file, and hashes it ("The cost of each
    question"). haskoin-store keeps the ids. Since 2026-12-04 the
    indexer reads the table of ids: see below.
  - The ids of the transactions of a block of 12,475: 1.7 ms against
    5.8 ms. The indexer reads the whole block and hashes each
    transaction. Since 2026-12-04 it reads the table of ids: see below.
  - A transaction of 7,607 outputs that 176 transactions spend: 13 ms
    against 52 ms, and 13 ms of processor time against 150 (24 against
    530 on 24 cores). For the spender of each output, the indexer reads
    and decodes the 176 spenders, 15 MB (`spendersFrom` of
    `Haskoin.Indexer.Settled.Txs`). haskoin-store keeps the spender of
    each output. Since 2026-12-04 the indexer takes the id of each
    spender from the table of ids and walks its inputs: see below.
    Since 2026-12-05 it reads nothing of a spender: `spenders.dat` holds
    the index of the input that spends each output.
  - The same transaction raw, 198 kB: 1.2 ms against 2.8 ms. The
    indexer decoded the transaction and encoded it again; haskoin-store
    writes the bytes it keeps in hex. Fixed on 2026-12-03: see below.
  - 100 unspent outputs after an offset of 50,000: 28 ms against 323 ms.
    The indexer read the first offset + limit outputs of the address with
    their transactions, sorted them and dropped the offset. Fixed on
    2026-12-03: see below.
- On 24 cores, the transactions of the largest block took the indexer
  118 ms, against 60 ms on 4 cores, as "Through HTTP" found on mainnet,
  and haskoin-store 45 ms.

The first three items of this list are why the index keeps the table
of ids, since 2026-12-04 ("The settled files", "Why these choices"), and
why the answers read it: see "The answers that read the table of ids,
since 2026-12-04" below.

**The raw transactions and the unspent outputs after an offset, since
2026-12-03.** A raw transaction is now the bytes of its block file, which
the scanner kernel checks and hashes, with nothing decoded (`findRaw` of
`Haskoin.Indexer.Settled.Txs`). The unspent outputs pass over an offset by
whole transactions, with the counts of the records of the address file,
and only the transactions of the page are read (`unspents` of
`Haskoin.Indexer.Answers`): haskoin-store orders the outputs by block and
place in the block, which is the order of the transaction numbers, and
only the outputs of one transaction by their ids and indexes. The same
script asked the same inputs of both servers again, in the setting of 4
cores, at height 164,620, at a load average of 1.2 to 3.0. Then the
indexer before (the binary of the table) and the indexer after asked the
changed requests at the same time, on the same 4 cores, in turn A B B A,
at a load average of 2.5 to 3.3. A cell gives the median and the 95th
percentile in milliseconds: haskoin-store from the first run, the
indexer before and after from the second. All gave the same bytes.

| Request | haskoin-store | Indexer before | Indexer after |
|---|---|---|---|
| `/transactions/raw`: 1 transaction of 7,608 inputs and outputs, 198 kB | 1.2 and 1.7 | 2.8 and 3.5 | 0.46 and 0.72 |
| 100 transactions | 1.4 and 1.6 | 1.1 and 1.5 | 0.83 and 1.1 |
| `/address/unspent`: 100 outputs of the busiest address after the first 50,000 | 27 and 33 | 309 and 353 | 13 and 15 |
| The same of the second busy address, of 614,804 unspent outputs | 36 and 45 | 160 and 233 | 13 and 14 |

The other requests took the time of the table above, within the spread
of the runs, but the pages of 200,000 unspent outputs: 1.63 s against
1.53 s for the busiest address, and 0.96 s against 0.86 s for the second,
when haskoin-store took 0.82 and 0.86 s, as before. Eight clients at once
got 1,060 to 1,080 answers a second from the indexer and 2,440 to 2,490
from haskoin-store, at 3.1 and 1.3 ms of processor time a request: the
same as before.

The slower pages of 200,000 unspent outputs came from the new code. It
tagged each output with its address, sorted all of them again, grouped
them by transaction, and grouped the page again by address. A throwaway
program timed three versions of `unspents` in one process, on the settled
files of the testnet4 index (height 164,472), inside 4 cores and 8 GB, 16
rounds in turn, each call between two major collections: before the
offset was passed over, with that first code, and with the code of now,
which keeps the list of each address in the order of its records and
cuts it at the transaction numbers of the page (`pageOutputs`). Medians:

| Page | Before | First code | Now |
|---|---|---|---|
| 200,000 outputs of the busiest address | 1,435 ms | 1,577 ms | 1,463 ms |
| Its time in the collector | 210 ms | 289 ms | 217 ms |
| Allocated more than before | | 217 MB | 15 MB |
| Copied by the collector more than before | | 165 MB | 7 MB |
| 200,000 outputs of the second address: time in the collector | 180 ms | 212 ms | 175 ms |
| Allocated more than before | | 192 MB | 10 MB |
| 100 outputs of the busiest address after 50,000 | 289 ms | 10.7 ms | 5.2 ms |

The whole time of a page of the second address swung between 0.69 and
0.96 s in every version, with the reads of its transactions: the time in
the collector and the bytes did not swing. All versions gave the same
outputs.

Cold, with the pages of the files of both servers dropped before each
request, each time on an input not asked before, on 4 cores: the
balances of 100 addresses took 9.6 ms on haskoin-store and 2.2 ms on the
indexer, the transactions of a block of 112 transactions 25 ms and
4.3 ms, one full transaction 1.2 ms and 1.9 ms. The newest 100
transactions of an address took 1.4 ms on both, and the unspent outputs
of 100 addresses 27 to 34 ms, with a 95th percentile of 0.4 to 0.55 s on
both. 24 cores gave the same picture. haskoin-store keeps 1 GB of its
database in its own memory, which the drop does not empty.

Eight clients at once, on 1,040 requests of a wallet's sync (balances
and unspent outputs of 100 addresses, 100 full transactions, the newest
100 transactions of an address), show what one request at a time hides.
haskoin-store answered 2,500 to 2,600 requests a second on 4 cores and
3,500 to 3,700 on 24; the indexer 1,090 to 1,100 and 1,590 to 1,630. A
request cost 1.3 ms of processor time on haskoin-store and 3.0 ms on the
indexer on 4 cores, 1.5 ms and 7.6 ms on 24. Alone, 100 full
transactions take 3.2 ms on both servers, but the indexer spreads them
over its cores: 9.5 ms of processor time, against 2.6 ms. The
collections of the runtime are not the cause: they took 9 to 15% of the
time of the indexer, which allocated 30 GB for 2,200 requests. On 24
cores, 31% of its processor time was in the kernel, against 20% on 4; I
have not looked for why.

`hw` asks for gzip, as http-client does by default, and haskoin-store
then compresses its answers; the indexer did not then (since 2026-12-05,
it does for a client of another machine: "Compression with gzip, since
2026-12-05" below). With gzip, the answers of haskoin-store were 2.5 to
10 times smaller, in the same time for small answers and 90 to 110 ms
more for the pages of 200,000 transactions. The table is without gzip.

Through the runs, the resident memory of the indexer grew from 89 to
356 MiB on 4 cores, and from 116 to 449 MiB on 24. haskoin-store held
1.1 GB on 4 cores (1.3 GB at most), and grew from 0.45 to 2.3 GB on 24:
it keeps 1 GB of its database in memory, and its runtime has 64 MB to
allocate in for each core (`-A64m`). Valkey held 8 to 10 MiB. On the
drive, haskoin-store took 17 GB after a sync of 15 minutes from the
local node. The index took 955 MB after a first build of 10 s, and the
indexer needs the 13 GB of block files of the node on the same machine.

On regtest, on the chain of `bench/check/store_compare.py`, every median
was under 3.2 ms on both servers. Eight clients got 6,100 to 6,400
answers a second from haskoin-store and 3,100 to 3,200 from the indexer,
on 4 cores. Publishing a new transaction took 88 to 118 ms on
haskoin-store and 88 to 145 ms on the indexer: the time of the node,
whose `sendrawtransaction` took 88 to 96 ms when asked directly.

**The answers that read the table of ids, since 2026-12-04.** The
history of an address, the ids of a block and the spenders of a
transaction take their ids from the table of ids ("The cost of each
question"). The same script asked the same inputs of haskoin-store and
of the indexer after this change, all of them, in the setting of 4
cores, at height 164,738, at a load average of 0.4 to 1.9. Then the
indexer before (57837b5, on a copy of the index) and after asked the
requests that the change can touch, at the same time, on the same 4
cores, in turn A B B A, at a load average of 1.3 to 4.7. A cell gives
the median and the 95th percentile in milliseconds: haskoin-store from
the first run, the indexer before and after from the second. All gave
the same bytes, but for `/health`.

| Request | haskoin-store | Indexer before | Indexer after |
|---|---|---|---|
| `/block/heights`: a block of 12,475 transactions, with the ids | 1.8 and 2.1 | 5.8 and 6.8 | 2.5 and 2.8 |
| `/transactions`: 1 transaction of 7,608 inputs and outputs | 13 and 15 | 52 and 58 | 17 and 17 |
| 100 transactions | 3.3 and 3.8 | 3.4 and 4.6 | 2.6 and 3.0 |
| `/address/ADDRESS/transactions`: all 1,000 of an address | 1.8 and 2.1 | 2.9 and 4.0 | 0.27 and 0.57 |
| 200,000 transactions of the busiest address | 235 and 254 | 1,168 and 1,189 | 60 and 68 |
| 200,000 transactions of the second busy address | 233 and 235 | 1,326 and 1,355 | 54 and 61 |
| `/address/unspent`: 200,000 unspent outputs of the busiest address | 859 and 886 | 1,614 and 1,660 | 910 and 924 |
| The same of the second busy address | 911 and 927 | 863 and 1,041 | 729 and 747 |

The other requests took the time of the first table, within the spread
of the runs. Of the three requests that the table of ids is for:

- The page of 200,000 transactions is now 4 times faster on the indexer
  than on haskoin-store, and costs 88 to 97 ms of processor time a
  request, against 3.1 to 3.6 s before and 241 to 248 ms on
  haskoin-store.
- The ids of the block of 12,475 transactions take 2.5 ms against
  1.8 ms on haskoin-store: 0.7 ms of the gap of 4 ms is left.
- The transaction of 7,608 outputs that 176 transactions spend takes
  17 ms against 13 ms on haskoin-store, and 35 ms of processor time
  against 13 (150 before): 4 ms of the gap of 39 ms is left. The
  indexer still read the 176 spenders, 15 MB, and walked their inputs,
  where haskoin-store keeps the spender of each output; on mainnet these
  reads were most of what was left ("The cost of each question"). Since
  2026-12-05 `spenders.dat` holds the index of the input, and none of
  the spenders is read: with the files in memory, one thread takes 7.7
  to 8.6 ms for the whole answer instead of 12.3 to 12.8, and 7.9 to 9.1
  ms of processor time instead of 23.5 to 24.3.

The pages of 200,000 unspent outputs read each transaction as before,
and are faster from the change of the workers that run the reads of a
question: 0.91 s against 1.61 s for the busiest address, where
haskoin-store takes 0.86 s, and 0.73 s for the second, where it takes
0.91 s.

**Under load, since 2026-12-04.** `bench/check/store_load.c` loads a
server with many clients at once, in closed and open loops. These
measures are on testnet4 at heights 164,778 to 164,794, with the same
node; their report is kept outside the repository. On 4 cores
and 8 GiB each, the indexer answers the sync of a wallet faster with 1
or 2 clients (1,461 answers a second against 724 with 1 client), serves
the most with 4 clients, 1,935 a second, and 1,630 to 1,650 with more;
haskoin-store serves 2,765 with 16 clients. With 8 cores and 16 GiB,
haskoin-store served 4,606 and the indexer 2,806. The indexer is at its
best with 4 clients on nearly every kind of request. It spends 1.70 ms
of processor time on an answer of the sync against 1.30 ms, 20 to 38 %
of it in the kernel: each question makes hundreds to thousands of small
reads, each a hand-off between threads (1,294 `futex` calls an answer
of the sync). A
throwaway build with `unsafe` reads, one read at a time for a question,
no timer for the gate and no count of users gave 16 % more answers on
the sync with 16 clients. Near its capacity, the indexer's 99th
percentile of a second rose to about 1 s once every 10 s: a burst that
the load itself repeated, and that the indexer of that time took badly
("The beat of 10 s was in the load"). With 128 to 512 clients
haskoin-store refused 95 to 96 % of the requests with status 429, and
the indexer answered them all, later. Both were killed by their limit
of 8 GiB under 16 to 64 pages of 200,000 unspent outputs at once: their
limits count requests, not memory. The indexer of 6da1727 held at most
505 MiB with 64 such clients ("Large pages under load").

**The knee at 4 clients was Warp's timeouts.** Warp keeps a timeout for
each connection in time-manager. Version 0.3.2, that of the snapshot,
changes it four times a request, and each change edits the one timer
queue of GHC's runtime, which every core shares. An edit leaves a value
to compute in the queue, and the next edit waits until it is computed.
Past as many clients as cores, the threads of the requests waited for
each other there: with 16 clients on 4 cores, each answer of `/health`
waited 9 times for a value that another core computed, and made 42
`futex` calls, against 0.2 calls with 4 clients. A bare
Warp server fell the same way, from 254,000 answers a second with 4
clients to 72,000 with 16. time-manager 0.4.2, which haskoin-store
also pins, renews a timeout at most once a second and pauses it without
the queue. With it, on 4 cores and 8 GiB with 16 clients, the indexer
gives 282,000 answers of `/health` a second instead of 43,000 (haskoin-store
158,000), 35,800 full transactions instead of 18,000 (39,400), 90,200
balances of one address instead of 35,900 (58,300), and 1,799 answers
of the sync instead of 1,651 (2,765), measured on 2026-12-04 with the
same node. The moves of threads between the cores that `+RTS -qm`
removed were not the cause: in a bare Warp server, the threads moved
less with 16 clients than with 4 (0.6 moves an answer against 1.0).
With `-qm` every thread ran on one core, where no edit waits for
another core.

**The versions of time-manager and Warp, checked on 2026-12-05.**
time-manager 0.5.1 fixed a timeout that, renewed just before it ran,
ran at once: 0.4.0 compared nanoseconds with microseconds there. 0.4.1
has the same fix, and the code of the timeouts is the same in 0.4.2 and
0.5.2 on Linux. With each of the three versions, a timeout of 30 s
renewed 0.5 s before it ran: 0.4.0 killed its thread, 0.4.2 and 0.5.2
scheduled it again. Since 0.4.0, a timeout is renewed at most once a
second, so it may run up to a second early: a kept-alive connection was
closed 29.1 to 30.0 s after its last answer with 0.4.2 and with 0.5.2,
idle or under 16 clients, and 30.0 s after it with 0.3.2. No connection
was closed earlier. Warp 3.4.18 and later need time-manager 0.5, which
needs http2 5.4.10 or later. The three, at time-manager 0.5.2, http2
5.4.14 and Warp 3.4.22, cost 1 to 3 µs more a request: on 4 cores, 3 to
6 % fewer answers of `/health` with 4 to 64 clients, up to 2 % fewer of
one transaction or one balance, and the same on the sync and on 100
transactions. time-manager 0.5.2 and http2 5.4.14 with Warp 3.4.17
gave about 1 % fewer answers, inside the noise at most points. So the
indexer keeps time-manager 0.4.2, as haskoin-store does, and Warp
3.4.17. Warp 3.4.19 to 3.4.22 fix defects of HTTP/2 and of the header
`Host`. Warp speaks HTTP/2 on the same port to a client that opens with
its preface, and `hw` asks in HTTP/1.1.

**Each connection held on a core, since 2026-12-05.** When the reads
from memory first came ("The cost of each question"), one client that
asked one full transaction at a time, on testnet4 inside 4 cores, got
4,100 answers a second, where it got 11,600 before, while 4 and 16
clients got 42,000 and 51,600 instead of 25,000 and 35,800. The cause
is a move of threads by GHC's runtime: when a thread waits for its
core, the runtime moves it to a core that has nothing to run, and wakes
that core. The thread of the one connection so ran each request on a
core that had slept, with its caches emptied in a deep sleep of the
processor, and took 148 to 158 µs of processor time where it took 74
µs among 4 clients; the dozen threads that each request started before
had kept the 4 cores awake. Neither the parallel collector (`-qg`), a
larger nursery (`-A64m`) nor a cold read explained it: each request
made the same 11.1 calls of the system to read. With `+RTS -qm`, which
stops the moves, the request took 77 µs; but with `-qm` every thread
that a question starts stays on the core of its question too. So Warp
starts the thread of each connection on the next core in turn, held
there (`connectionsInTurn` of `app/Serve.hs`), and the threads of the
parts of a question still move: a thread that a held thread starts is
not held (`threadCapability`), and a page of 200,000 transactions,
which runs on every core, took 64.7 and 63.4 ms with held connections
against 65.0 and 61.3 ms without. On testnet4 inside 4 cores, a full
transaction, against 6da1727, in turn A B B A: with 1 client 14,633
to 14,650 answers a second instead of 12,385 to 12,425; with 4, 51,343
to 51,767 instead of 26,153 to 26,215; with 16, 57,145 to 57,229
instead of 37,827 to 37,911. The median is lower at each point, but
the 99th percentile is higher with 1 client (0.24 ms against 0.16) and
with 16 (1.65 to 1.67 ms against 1.29 to 1.31): a request waits for
the others of its core, where it could take any core that had nothing
to run.

**A huge question on a thread of its own, since 2026-12-05.** Held
connections ("Each connection held on a core") made the light requests
wait behind the pages of 200,000 items. GHC's runtime lets a thread run
for a slice of 20 ms by default (1 ms in the program since 2026-12-06)
before the next thread of its core runs, and it hands a thread that
waits for its core to a core that has nothing to run, but it never moves
a held thread. A page ran on the held thread of its connection, so a
light request that came on that core waited until the slice of the page
ended. Now a huge question, about more than 5,000 items, runs its turn,
its reads and the encoding of its answer, on a thread of its own that no
core holds (`apart` of `Haskoin.Indexer.Web.Gate`), and the thread of
its connection waits for it. A light or heavy question keeps the thread
of its connection: it ends within milliseconds, and a thread of its own
for the heavy ones too cost the balances of 100 addresses 1.3 to 2.3 %
of their answers a second with 1 and 4 clients.

Light requests at 1,000 a second on 64 connections (the balance of one
address, a transaction by its id), beside pages of 200,000 items asked
back to back by 4 clients or by 1, on testnet4 inside 4 cores: the
median and the 99th percentile in ms, and the pages answered a second.
"Own thread" is this change. With no connection held, one client that
asks one transaction at a time lost two thirds of its answers. The
slices are an option of the runtime. The other columns ran with GHC's
slice of 20 ms; the program has run with the slice of 1 ms since
2026-12-06 ("Why the runtime keeps its default options, all but the
slice"):

| Pages beside | 6da1727 | d7b3b10 | Own thread | No connection held | Slice of 5 ms | Slice of 1 ms |
|---|---|---|---|---|---|---|
| Transactions, 4 clients | 5.28, 51.3; 23.6 | 5.39, 34.5; 21.9 | 3.85, 27.9; 21.6 | 3.36, 30.2; 22.2 | 3.25, 18.6; 22.5 | 1.74, 11.9; 22.5 |
| Transactions, 1 client | 0.50, 19.0; 17.1 | 0.53, 19.7; 15.3 | 0.42, 17.6; 15.3 | 0.48, 17.8; 16.0 | 0.69, 12.5; 15.3 | 0.61, 9.6; 15.1 |
| Unspent outputs, 4 clients | 0.25, 16.6; 6.0 | 4.29, 33.6; 10.8 | 1.43, 29.4; 9.9 | 1.36, 30.4; 10.2 | 2.65, 17.6; 10.7 | 1.52, 14.6; 10.6 |
| Unspent outputs, 1 client | 0.21, 12.3; 5.2 | 0.34, 16.8; 7.0 | 0.50, 17.2; 6.3 | 0.41, 17.1; 6.7 | 0.34, 12.7; 7.0 | 0.30, 11.2; 7.1 |

Among light requests at 12,666 a second on 64 connections, beside 2 or 8
clients that ask pages of 200,000 transactions (the mix of "The turns of
the questions"), the median of the light requests was 7.2 to 7.6 ms with
6da1727, 3.2 to 4.4 with d7b3b10, 3.2 to 4.3 on its own thread, 3.7 to
4.7 with no connection held, 1.8 to 3.0 with a slice of 5 ms, and 1.1 to
1.3 with a slice of 1 ms; the 99th percentile 64 to 94, 32 to 43, 32 to
40, 33 to 37, 18 to 24, and 12 to 13 ms. There no core is free for a
light request, held or not, until a slice ends. Beside 4 clients that
ask pages of unspent outputs, the median stays above that of 6da1727,
whose pages took longer: the server answers 1.8 times as many pages a
second, and the collector stops the program 38 to 44 % of the time
against 24 %.

Against d7b3b10, in turn A B B A, the thread of its own cost nothing
else: the balances of 100 addresses gave 1,524 to 1,565 answers a
second with 1 client against 1,532 to 1,563, 2,817 to 2,827 with 4
against 2,780 to 2,821, and 2,608 to 2,615 with 16 against 2,597 to
2,601; 100 full transactions 572 to 599 with 1 client against 577 to
597, and 658 to 660 with 4 against 658 to 659. The sync and one
transaction did not change. Alone, a page of 200,000 transactions took
60.0 to 60.1 ms against 58.4 to 59.1, and one of 200,000 unspent
outputs 137 to 139 ms against 141 to 142, measured with the heavy
questions on their own threads too, which run a huge one the same way.

**A page run by run, since 2026-12-05.** The thread of its own did not
free the light requests of the mix: there two or eight clients ask
pages of 200,000 transactions back to back, and a page read its ids on
every core while it worked out its places on one more thread, at once
(`togetherFor`). Now a page cuts its numbers into runs of near
numbers, as the reads of its ids did, and each run reads its ids and
works out its places on the threads of `inParallel` (`txRefs` of
`Haskoin.Indexer.Settled.Addresses`): the threads of a page share all
its work, from one counter, and end together, where the thread of the
places ran on beside the others. Why the light requests then wait less
was not measured: the threads of `inParallel` live as long as the page
too.

Against faa1f3f, in turn A B B A, on testnet4 inside 4 cores, warm
(2026-12-05): in the mix, light requests had a median of 1.2 to 1.5 ms
with 2 clients of pages against 3.2 to 3.4, and 1.5 against 3.1 to 3.5
with 8, a 99th percentile of 27 to 29 ms against 32 to 33; a page of
200,000 transactions alone took 47.6 to 48.8 ms against 60.8 to 62.7, and
gave the same bytes. A page of 200,000 unspent outputs took 140 to 142 ms
against 142 to 143; 100 full transactions and the sync, with 1, 4 and
16 clients, got as many answers a second, within 1 %. On mainnet inside
4 cores, with the benchmark `answers`, the page of the 200,000 newest
transactions of an address with 1.5 million unspent outputs took 66.0
to 66.5 ms against 85.9 to 86.8 warm, and 182 to 200 against 201 to
203 cold. On testnet4, such a page allocates as many bytes, 2,096 a
transaction against 2,116, and the collector copies 343 against 613.
With 1,000 light requests a second beside 4 clients that ask such pages
at 20 a second, light requests had a median of 0.63 to 0.67 ms against
1.33 to 1.43, and a 99th percentile of 17.6 to 17.7 ms against 23.6 to
24.4; the server used 44 to 45 s of processor time against 59. Beside 1
client at 14 pages a second, the median was 0.29 to 0.31 ms against
0.36 to 0.46, the 90th percentile 10.7 to 10.8 ms against 9.5 to 10.1,
and the processor time 32 s against 42 to 44. With pages back to back,
the clients got 18 to 24 % more pages, and the light requests beside
them had a median of 4.9 ms against 4.0 with 4 clients, and 0.54
against 0.44 with 1, in one run each.

Four other ways were measured, on the mix and alone. Each kept the
halves at once, or ran them one after the other.

| Way | Mix, 2 clients | Mix, 8 clients | Page of transactions alone | Page of unspent outputs alone |
|---|---|---|---|---|
| A huge question on 2 threads of 4, its share of the turns | 3.3 to 3.5 against 2.8 to 3.1 | 3.3 to 3.5 against 3.3 | 58.9 to 59.1 against 59.2 to 60.1 | 152 to 154 against 137 to 140 |
| Its first pass from memory on 1 thread, the halves at once | 2.1 to 2.4 against 3.5 to 3.7 | 2.9 to 3.3 against 3.3 to 3.5 | 62.0 to 62.4 against 59.9 to 60.4 | 164 to 167 against 143 to 144 |
| The ids, then the places on every core | 1.2 to 1.7 against 3.3 to 3.6 | 1.5 to 1.8 against 3.3 to 3.5 | 66.3 to 67.4 against 60.1 to 61.6 | the same |
| The same on 2 threads | 1.0 against 3.3 to 3.8 | 1.4 against 3.0 to 4.5 | 72.2 to 72.3 against 59.9 to 60.1 | not measured |

The mix in medians of ms, a page alone in ms, each way against the
program of faa1f3f, but the second, against d7b3b10 with a huge question
on a thread of its own. A bound on the threads of a huge question, as
many as its turns give it cores, freed no core for the light requests
and slowed the pages of unspent outputs, which need every core. The halves one after the other freed cores, but each
page then took longer alone. Without the halves at once, on the binary
of d7b3b10, the mix was 1.2 to 2.0 ms against 3.4 to 3.7, and a page
alone 68 to 70 ms against 60.

**The unspent outputs from a height, since 2026-12-04.** A page of
unspent outputs from a height or a transaction read every unspent output
of the address to find where the page starts: 35 MB for the 2,227,769
outputs of the busiest address of testnet4, whose 100 outputs from a
height took 27 ms, where haskoin-store took 1.1 ms. The record keeps
the unspent outputs by falling transaction number, so a search finds
the start (`unspentRank` of `Haskoin.Indexer.Files.Address.Lookup`):
no read when the start falls in the 4,096 bytes that the lookup of the
record read, else one read of 256 outputs, 4,096 bytes, for each step,
which halves the outputs left. The indexer before (b70b74c) and after
ran on testnet4 near height 164,850, inside 4 cores and 8 GiB, in turn
A B B A. With 1, 4 and 16 clients that asked 100 outputs of the two
busy addresses from 100 heights each, the indexer answered 1,942, 2,728
and 2,826 requests a second instead of 48, 62 and 61, at 1.2 to 1.3 ms
of processor time an answer instead of 21.5, and stayed under 285 MiB
resident instead of 703 to 1,131 MiB. One request at a time, 100
outputs from height 82,356 took 0.73 ms instead of 27.5 for the busiest
address, and 0.53 ms instead of 7.1 for the second, of 614,804 unspent
outputs. All answers had the same bytes. A page of 200,000 outputs
from a height reads 3.2 MB of the list instead of 35 MB, and took 1 to
4 % less time; the other requests took the time of before, within the
spread of the runs. On mainnet, 100 outputs of the largest record from
a height take 0.43 ms instead of 17, and 1.5 to 1.8 ms instead of 35 to
37 cold ("Measured").

**The unspent outputs from the index alone, since 2026-12-05.** Each
unspent output of a page was read with its transaction from the node's
block file, and the transaction decoded, for the index of the output,
its script, and a check that the output pays the key and the amount of
the record. The record gives the transaction, the place in the block
and the amount of each output. The table of ids gives the id, and
`txs.dat` where the outputs of the transaction start, with one read of
each for a run of numbers near each other, a run at a time
(`unspentsOf` of `Haskoin.Indexer.Settled.Addresses`); the script is
the one of the address asked ("Why these choices"). The indexer before
(09072ab) and after ran on testnet4 near height 164,900, inside 4 cores
and 8 GiB, in turn A B B A. One request at a time, all the unspent
outputs of 100 used addresses took 3.7 ms instead of 11.1
(haskoin-store, in the first table of this part: 11), and 12.1 ms
instead of 26.7 cold; 200,000 unspent outputs of the busiest address
200 ms instead of 915 (haskoin-store: 835), and 178 ms instead of 728
for the second. Under load with 1, 4 and 16 clients, the requests of
100 addresses got 238, 363 and 329 answers a second instead of 88, 103
and 98, at 8.9 to 9.9 ms of processor time an answer instead of 33 to
35, and those of 100 outputs from a height 5,921 to 21,267 instead of
1,940 to 2,830; the pages of 200,000 outputs, with 1 and 2 clients, 5.2
and 5.9 a second instead of 1.2 and 1.4, at 0.25 to 0.26 s of processor
time instead of 2.2 s, and the server stayed under 760 MiB resident
instead of 1,021. The sync of a wallet answered 2.3 to 2.9 % more
requests a second with 2.3 to 3.2 % less processor time: its unspent
outputs took 1.2 ms instead of 1.8 at the median, and are about 5 % of
its time. The other requests took the time of before, within the noise.
All the answers had the same bytes: those of 1,000 requests for the
unspent outputs of 63,694 addresses of every kind (P2TR, P2WPKH, P2WSH,
P2SH, P2PKH), and those of the comparison with haskoin-store on
regtest. On mainnet, the newest 200,000 unspent outputs of the largest
record take 0.23 to 0.24 s instead of 0.76 to 0.82, and all its 1.5
million 1.2 to 1.5 s instead of 6.1 to 9.9 ("Measured").

**The turns of the questions, since 2026-12-04.** The gate of the
server admitted 100 questions, and all of them ran at once. A timer for
each question queued them in the timer queue of the runtime, and so ran
fewer at once, by accident. Without that timer, light questions gained,
but the sync of a wallet fell past 16 clients: 1,660 answers a second
with 64 clients and 1,570 with 128, against 1,860 and 1,850, with a 99th
percentile of 281 and 519 ms against 97 and 149 ms. Each answer also
took more processor time, 1.91 ms against 1.71 ms with 64 clients: many
heavy questions at once cost more each, in the collector and in the
hand-offs of their threads between the cores. So the gate
(`Haskoin.Indexer.Web.Gate`) now has two bounds:

- It admits 100 questions, as decision 8 says. A question that finds no
  room within a second is refused with 429, as before. Only a question
  that waits for room starts a timer.
- Of the admitted questions, a light one, about one item, runs at once.
  The others run in turns, one a core (4 on 4 cores, `turnsOn`): a heavy
  question, about many items, takes one turn, and a huge one, about more
  than 5,000 items, as a page of a limit of 0, takes two. Those that find
  too few turns free wait for them, with no timer and no refusal.

Both queues serve the questions in the order in which they came, and
each question that waits watches a value of its own, which the question
before it changes. With a plain count that every waiting question
watched, each change woke them all: with a bound of 4 for every
question, the sync with 64 clients gave 1,589 answers a second against
1,902 in order (99th percentile 226 ms against 76 ms), and the balances
of one address 3,600 a second against 46,600. A bound for every question
made the light ones wait behind the heavy ones: 44,700 balances of one
address a second with 16 clients, against 150,000 when they take no turn.

The huge questions take two turns for the light ones. Beside light
requests asked at 12,666 a second, 8 clients asked pages of 200,000
transactions of a busy address, 23 MB each. With 4 such pages at once,
6,200 to 11,100 light requests a second were answered, with a median of
0.7 to 4.2 s; with 3, 9,500 to 11,200; with 2, all of them, with a
median of 8 ms. 37b9d66 answered 10,700 to 11,200, and b70b74c about
290. Pages of 5,000 transactions and questions of 100 full
transactions, 4 at once beside the same light requests, let them all
through. A bound of 2 for every heavy question cost the closed loops of
few clients instead: the balances of 100 addresses with 4 clients gave
2,614 answers a second against 2,852 with 37b9d66.

Measured on 2026-12-05 on testnet4 with the harness of the campaign,
each server on 4 cores and 8 GiB, in the order A B B A, in two runs:
against 37b9d66 (time-manager 0.3.2), and against b70b74c (time-manager
0.4.2, no bound on what runs). The machine was slower in the second run,
on both sides. Answers a second, with the 99th percentile or the
processor time of an answer:

| Requests, clients | 37b9d66 | Turns | b70b74c | Turns |
|---|---|---|---|---|
| Sync of a wallet, 16 | 1,685 | 1,926 | 1,858 | 1,923 |
| Sync of a wallet, 64 | 1,654, 285 ms | 1,914, 190 ms | 1,806, 96 ms | 1,856, 195 ms |
| Sync of a wallet, 128 | 1,637, 559 ms | 1,887, 304 ms | 1,800, 157 ms | 1,839, 309 ms |
| 100 full transactions, 4 | 430 | 431 | 409 | 409 |
| 100 full transactions, 16 | 410, 7.97 ms | 430, 7.75 ms | 357, 9.26 ms | 407, 8.20 ms |
| 100 full transactions, 64 | 410, 7.98 ms | 426, 7.79 ms | 302, 10.7 ms | 406, 8.24 ms |
| Balances of one address, 64 | 34,800 | 148,900 | 76,500 | 132,200 |
| Balances of 100 addresses, 4 | 2,820 | 2,840 | 2,320 | 2,265 |
| Balances of 100 addresses, 16 | 2,186, 9.2 ms | 2,824, 8.0 ms | 2,436, 14.2 ms | 2,310, 9.7 ms |
| Unspent outputs of 100 addresses, 16 | 97.6, 318 ms | 104, 193 ms | 97.8, 370 ms | 102, 202 ms |
| History of an address, 16 | 16,067, 1.9 ms | 25,608, 3.5 ms | 26,726, 2.8 ms | 25,003, 3.6 ms |
| Light requests beside 8 clients of huge pages | 10,700, 2.9 s | 12,670, 64 ms | 290 | 12,670, 65 ms |

The last row asks 12,666 light requests a second, beside 8 clients
that ask pages of 200,000 transactions: those clients got 9.2 pages a
second from 37b9d66, 24 from b70b74c, and 17.3 with the turns. No point
of the panel of the campaign, 34 in all, gave fewer answers a second
than 37b9d66. The server held at most 194 MiB through the sync with 64
clients, against 223 MiB with 37b9d66; 232 MiB against 404 MiB with
b70b74c.

Against b70b74c, two points lose answers. The balances of 100
addresses with 16 clients: 16 at once gave more than 4 at once. The
history of an address with 16 clients: 16 % of its pages hold 101 to
994 transactions, and wait for a turn. The 99th percentile of the sync,
and of the history of an address, is that of their heavy requests.
Light requests no longer wait (median 1.1 ms against 26.9 ms with
37b9d66 and 31.7 ms with b70b74c, with 64 clients), so the wait falls
on the heavy ones. Each client waits for its answer before it asks
again, so the mean time of a request is the clients over the answers a
second: with 64 clients, 33.4 ms against 38.7 ms with 37b9d66, and
34.5 ms against 35.4 ms with b70b74c. A wallet syncs in less time.

Both losses were measured again on a quiet machine, 2026-12-05, and
are real: 2,338 balances of 100 addresses a second with 16 clients
against 2,424 with b70b74c, with 3.23 cores busy against 3.40, and
25,500 histories against 27,224. Two other thresholds were tried, and
neither was kept. With balances of at most 100 addresses light, 16
clients got 2,445 answers a second, but with 64 the 99th percentile
went from 31 to 60 and 67 ms, and that of the sync from 194 to 288 ms.
With pages of at most 1,000 items light, 16 clients got 27,395
histories a second, but beside 8 clients that ask pages of 1,000
transactions, the small requests waited more (median 0.58 ms against
0.36, 99th percentile 2.3 against 1.5): such pages no longer waited
for a turn. The reads from memory first (in "The cost of each
question") remove both losses: with 16 clients, 2,603 balances a
second against 2,443 with b70b74c, and 35,700 histories against
27,000.

On the mainnet index, inside 4 cores and 8 GB, 64 clients asked 800
questions of 100 full transactions each through the gate (the mode
`gate` of the benchmark `answers`), twice for each bound. Cold, 4 at
once gave 92 and 98 answers a second, and no bound 87 and 94; the 99th
percentile was 0.79 to 0.89 s against 2.3 s. The reads of each question
already keep the drive busy: more questions at once read no faster.

The report of `/health` reads no file, and no longer counts itself among
the users of the open index (`readLayers`): 6 % more answers a second
with 16 and 64 clients. A count of the users with atomic instructions of
the processor, in place of STM, gave nothing to the other questions (the
balances of one address with 64 clients: 149,829 answers a second
against 149,513), and was not kept.

**The beat of 10 s was in the load, since 2026-12-05.** In the first
benchmark under load, the indexer's 99th percentile of a second rose to
about 1 s once every 10 s, near its capacity, in an open loop of the
sync. No task of the server caused it. `store_load.c` asked the requests
of a pool in one order drawn from its seed, and started that order again
after the last request: every N / R seconds for N requests asked at R a
second. Some stretch of the order asked costlier requests than the rest,
so the same burst came once a cycle. The beat followed that period,
which the load set, and not the 10 s of the task that asks the node for
its facts (`watchFacts`). With the 13,877 requests of one pool, the beat
came every 11.32 s at 1,228 requests a second (11.30 s by N / R), and
every 10.26 s at 1,354 (10.25 s). With the 14,018 requests of the first
benchmark, it came every 10.34 s at 1,354 (10.35 s). With the 13,877
requests twice over, at 1,354, it came every 20 or 21 s (20.50 s):
folded on 20.50 s, the 99th percentile of a second rose and fell by
725 ms; folded on 10 s, by 90 ms, no more than on periods that nothing
sets (71 ms, the median of ten periods from 6.3 to 15.7 s). The major
collections did not cause it either: under that load, one came every 68
to 84 ms (median), and none took more than 9 ms. At 1,354 requests a
second of the sync, with the same order, on 4 cores and 8 GiB, each
version of the indexer answered so (milliseconds; the beat is how much
the 99th percentile of a second rose and fell over a cycle, by the mean
of each tenth of the cycle):

| Indexer | Median | 99th percentile | 99.9th percentile | Slowest | Beat |
|---|---|---|---|---|---|
| 37b9d66 | 10.9 | 251 | 520 | 807 | 315 |
| b70b74c, time-manager 0.4.2 | 1.78 | 88 | 155 | 301 | 77 |
| 43c04da, the turns of the gate | 1.18 | 50 | 73 | 109 | 27 |
| 6da1727 | 0.98 | 44 | 66 | 116 | 21 |

Every version got the same burst; what changed is how it took it. The
old indexer served fewer requests a second when more ran at once (1,935
with 4 clients, 1,630 to 1,650 with more: the knee at 4 clients), so a
burst that raised the count of requests at once also slowed them, and
the queue grew. time-manager 0.4.2, which removed the knee, removed most
of the beat, and the turns of the gate most of the rest. With the pool
twice over, whose burst was the strongest, the 99th percentile of a
second of 6da1727 rose and fell by 21 ms over a cycle, against 725 ms,
and its slowest answer took 103 ms, against 1,532 ms with 37b9d66. One
run of 300 s for each version and each pool, on 2026-12-05.

Since then, `store_load.c` draws a new order for each pass over the
pool, from the seed and the number of the pass, and keeps the order of
before for the first pass. Costly requests still come together where a
draw puts them, but at no fixed period. At 1,354 requests a second of
the sync, folded on N / R (10.25 s), the 99th percentile of a second of
37b9d66 rose and fell by 98 ms, no more than on the ten periods that
nothing sets (87 ms, their median), where the order of before gave
245 ms (35 ms on the ten); that of 6da1727 by 5 ms (7 ms), where it gave
19 ms (3 ms). The tails of the open loops before 2026-12-05 hold the
beat of their order.

**Large pages under load, since 2026-12-05.** The indexer of 6da1727 ran
on testnet4 inside 4 cores and 8 GiB. For 30 s, 4, 16 and then 64
clients asked pages of 200,000 items of the busiest address without a
pause, beside 1,000 light requests a second (balances and transactions)
on 64 connections. The memory did not grow with the clients. Such a page
is a huge question of the gate, which takes two of the four turns: two
pages at most are built at once, and a question that waits for its turns
holds no answer yet. What grew was that wait, by the count of clients:

| Pages of 200,000 | Clients | Resident memory at most | Pages a second | Median time of a page | Light requests: 99th percentile |
|---|---|---|---|---|---|
| Unspent outputs, 57 MiB of JSON each | 4 | 494 MiB | 6.3 | 0.60 s | 17.6 ms |
| | 16 | 477 MiB | 6.4 | 2.47 s | 18.1 ms |
| | 64 | 505 MiB | 6.3 | 9.58 s | 20.4 ms |
| Transactions, 22 MiB of JSON each | 4 | 318 MiB | 23.7 | 0.17 s | 49.0 ms |
| | 16 | 320 MiB | 24.0 | 0.66 s | 48.4 ms |
| | 64 | 321 MiB | 23.9 | 2.64 s | 48.5 ms |

Every request had its answer. The resident memory reached its peak in
the first 4 s, and was still there 15 s after the load: the runtime
keeps the memory that it took. The indexer of the first benchmark under
load was killed by its limit of 8 GiB with 16 to 64 pages of unspent
outputs at once; which change ended that was not measured, since no run
may reach the limit.

**Memory under a load of small requests, since 2026-12-05.** With 16
clients that asked `/health` without a pause, the resident memory of the
indexer grew by 20 MiB a second, from 150 to 1,852 MiB in 90 s on
testnet4 (4 cores, 8 GiB), and fell back to 142 MiB when the load
stopped; the answers a second fell from 283,000 to 224,000 in the same
90 s. Its cause is not time-manager: with 0.3.2, the memory grew by the
same 81 bytes a request, at its lower rate. Warp reads each connection
into blocks of 16 KiB that the package recv takes with `malloc`, outside
GHC's heap, and that a finalizer frees once the collector finds a block
dead. A connection fills a block with about 200 requests of 71 bytes, in
some 13 ms, and a minor collection came every millisecond: each block
outlived the minor collections, and only a major one could free it. A
major collection comes when the old generation has doubled since the
last one, and each of these requests added about 2 bytes to it: in 90 s,
112,252 blocks (1.7 GiB) waited, and no major collection came. A bare
Warp server with 50 MiB of live data grew the same way, by 33 MiB a
second, until a major collection at 50 s; with less than 1 MiB of live
data, it made a major collection every second and stayed under 70 MiB.
The pile also slowed the answers: each minor collection copied 49 KiB at
the start and 290 KiB at the end, and the minor collections took 40.2 s
of processor time in all, against 6.0 s for the same load with a major
collection every second. On mainnet, whose live data is about 650 MB
instead of 42 MB, the old generation takes some 15 times as long to
double: the blocks would pass 8 GiB first (an estimate, not measured).

Since then, while it serves, the program makes a major collection every
10 seconds (`freeReceiveBuffers` in `app/Serve.hs`). Under the same load,
the server stayed at 330 MiB, and gave 283,000 answers a second to the
end. Through 5 minutes of `/health` with 16 clients, it held 333 to 373
MiB, and 553 MiB for the 18 s that a new block took, where it reached
3,253 MiB before; it gave 289,000 answers a second in every 30 s, where
it fell to 219,000 before. Each collection took 1 to 2 ms of processor
time on testnet4, whose index the collector does not copy: its arrays
are not made of pointers. On mainnet, it also copies the mempool layer:
6 to 7 ms a collection with the 32,256 transactions that mainnet's
mempool held, and 30 ms with 150,000 (measured below). Under the sync of
wallets on testnet4, at 1,472 requests a second (75 % of the capacity
with 16 clients), the collection changed neither the tail nor the
memory, in turn A B B A of 300 s each: with it, a 99.9th percentile of
75.6 and 76.0 ms, a slowest answer of 114 and 113 ms, and 211 and 215
MiB at most; without it, 75.0 and 76.4 ms, 123 and 112 ms, and 210 and
222 MiB. That load makes major collections of its own: one every 68 to
84 ms (median) at 1,354 requests a second. GHC's own major collection
after 0.3 s without work frees the blocks after a burst: the collection
every 10 seconds is for a load without a pause. Warp has no setting for
these blocks, and a shorter timeout does not help: a dead block waits
for a major collection all the same. `+RTS -A64m` left fewer blocks to
the old generation (29 MiB after 90 s), but took 470 MiB from the start
and gave 16 % fewer answers. The fix belongs to recv, and the build of
this repository has it since then ("The receive buffers in GHC's heap",
below).

The blocks of the recv of Hackage that waited for a major collection, on
testnet4, with `/health` asked on 16 connections at a fixed rate, or by
16 clients without a pause:

| Requests a second | Without the collection every 10 seconds | With it: 10 seconds of blocks at most |
|---|---|---|
| 1,000 | 10 MiB after 2 minutes, growing, no major collection | 0.8 MiB |
| 10,000 | 92 MiB after 2 minutes, growing, no major collection | 8 MiB |
| 100,000 | 477 MiB at most, with major collections at 53 and 115 s | 77 MiB |
| 16 clients: 224,000 to 286,000 | 1.7 GiB after 90 s, growing, no major collection | 210 MiB, measured |

The blocks grew by 79 to 87 bytes a request at each rate. A wallet that
syncs now and then leaves pauses, after which GHC's own collection frees
them. Without a pause of 0.3 s, at 1,000 requests a second, they would
reach 0.3 GiB in an hour, and 2.7 GiB at 10,000, unless a major
collection came first.

**The receive buffers in GHC's heap, since 2026-12-05.** The build of
`stack.yaml` links a copy of recv 0.1.3, the version of the snapshot, in
`vendor/recv-0.1.3`. It differs from the release in one function: it
takes each block with `mallocPlainForeignPtrBytes`, pinned in GHC's
heap, where the collector counts its 16 KiB. A block that dies before a
minor collection goes with it, with no finalizer to run. The blocks that
reach the old generation fill it, and the major collection comes when
they have doubled it: 247 and 252 times in a run of 5 minutes of
`/health` with 16 clients, where the recv of Hackage with the collection
every 10 seconds made 69 and 71. Through those 5 minutes, on testnet4
inside 4 cores and 8 GiB, in turn A B B A for the two builds that keep
the collection, then once each without it:

| recv | Collection every 10 seconds | Resident memory: idle, median, most | Answers a second |
|---|---|---|---|
| Of Hackage | yes | 149, 382, 605 MiB; 146, 378, 381 MiB | 297,736; 295,175 |
| The copy | yes | 150, 152, 152 MiB; 151, 152, 152 MiB | 301,547; 300,169 |
| Of Hackage | no | 150, 2,369, 2,899 MiB | 256,181; 223,000 to 287,000 in each 30 s |
| The copy | no | 156, 158, 158 MiB | 309,721 |

With the copy, the memory did not move from the idle server's, with or
without the collection, and the server gave 1.3 to 1.7 % more answers a
second than with the recv of Hackage. In points of 10 s, A B B A, of the
sync, `/health` and one transaction at 1, 4, 16 and 64 clients, the copy
gave as many answers a second, 0.6 % fewer to 1.7 % more, inside the
noise, and the same tail; the memory under `/health` fell from 249 to
350 MiB to 148 to 151 MiB, and stayed at 175 MiB under the sync. The 62
answers timed one at a time had the same bytes, and the two that looked
slower took no longer when timed 200 times. A pinned block of 16 KiB is a
large object, which GHC allocates under the lock of its storage manager:
once a block, so once for some 200 small requests.

The collection every 10 seconds stays: a build without this `stack.yaml`,
such as one of the package from Hackage with Cabal, links the recv of
Hackage. With the copy, the one run without the collection gave 3 % more
answers a second than the two with it: one run is too few to tell. The
copy goes when a release of recv has the fix, and the collection with it
(`vendor/README.md` says how). A fork of recv in a repository of its own,
named by commit in `stack.yaml`, was rejected: one more repository to
keep, for one function.

On mainnet, the collector copies the mempool layer, and almost nothing
else. A throwaway program measured one major collection on 2026-12-05,
inside 4 cores and 8 GB (`+RTS -N4`), over the index at height 978,084,
the tip layer that the follower made of the next 100 blocks from the
node's files, and mempool layers made of the transactions of the blocks
below, each with the outputs that it spends (`addTx`, as the follower of
the node does):

| Live data | Pause | Processor time | Copied |
|---|---|---|---|
| The index alone, 502 MB | 0.3 to 0.9 ms | 0.4 to 1.0 ms | 0.1 MB |
| With a tip layer of 100 blocks, 576 MB | 0.6 to 3.4 ms | 0.8 to 4.2 ms | 1.4 MB |
| With a mempool of 32,256 transactions, 615 MB | 5.8 to 7.4 ms | 18 to 22 ms | 39 MB |
| With a mempool of 150,000 transactions, 784 MB | 30 to 35 ms | 112 to 119 ms | 199 MB |

The tip layer is made of arrays without pointers, which GHC keeps as
large objects and does not copy: a tip of 243 blocks copied the same 1.4
MB. The mempool layer is made of maps of small objects, some 1.3 KB a
transaction; 32,256 transactions are what mainnet's mempool held when
the follower of the node was measured ("Measured on mainnet" of "The
mempool and the node"). A load makes more major collections than the one
every 10 seconds: what the answers in progress hold at a minor
collection fills the old generation. Under 8 threads that asked 100
whole transactions for 30 s, the library of 2026-12-05, which reads each
transaction in a thread of its own, made 131 major collections with
32,256 transactions in the mempool and 94 with 150,000, and the
collector took 20 and 26 % of the processor time. The same transactions
read one by one in each thread made 26, and the collector took 6 % (the
table of "Why the runtime keeps its default options, all but the
slice").

Two ways cut the pause, measured the same way. The non-moving collector
(`+RTS -xn`) paused 0.2 to 0.7 ms at both sizes, and the load gave 1 to
4 % fewer answers, but its heap held 1,579 MiB in place of 1,286 with
32,256 transactions, and 3,228 MiB in place of 1,982 with 150,000. The
mempool layer in a compact region (`GHC.Compact`), which the collector
does not copy, paused 1 to 5 ms with 32,256 transactions and 4 to 6 ms
with 150,000, and the load at 150,000 gave 551 answers a second in place
of 495; the region took 14 and 102 ms of one core to make (48 and 267
MB). A region is made once and not changed: the layer would have to be
made again into one now and then, the new transactions staying in the
heap until then. A region also refuses pinned bytes, which the mempool's
`Network` holds (its user agent and the scripts of its genesis
transaction): the region would hold the maps, not the network. Neither
is done: the pause of the mempool that mainnet holds is a few
milliseconds.

**Compression with gzip, since 2026-12-05.** `hw` asks every question
with `Accept-Encoding: gzip`. The indexer now compresses an answer of
1 KiB or more for a client of another machine that asks for it, at level
1 of zlib, and gives a client on the loopback every answer plain
(`Haskoin.Indexer.Web.Compress`). haskoin-store compresses every answer,
83 bytes included, for every client that asks, at level 1 too: its
answers in gzip have the bytes of zlib's level 1 (the page of 200,000
transactions of the busiest address: 8,982,889 bytes on both).

A throwaway program asked the indexer on testnet4 each request of the
sync of 250 wallets and of the other workloads of the load benchmark,
one at a time, and compressed each answer with the package zlib at the
levels 1, 3 and 6, five times each (twice above 1 MB), on a core of its
own, and took the median time. The sync, 13,877 answers of 68,978 bytes
on average:

| Level | Bytes an answer | Smaller by | Processor time an answer |
|---|---|---|---|
| none | 68,978 | | |
| 1 | 24,966 | 2.76 times | 385 µs |
| 3 | 24,682 | 2.79 times | 425 µs |
| 6 | 23,215 | 2.97 times | 844 µs |

By size, at level 1 (every workload; the time to deliver adds the
compression, the sending at the rate of the link, and the decompression
by the client, in series, with no latency):

| Size of the answer | Answers | Smaller by | Compression | Faster to deliver on a link below | Plain against gzip at 10 Mbit/s | At 100 Mbit/s |
|---|---|---|---|---|---|---|
| 0 to 256 B | 7,152 | 1.27 times | 14 µs | 22 Mbit/s | 0.16 and 0.15 ms | 0.016 and 0.029 ms |
| 256 to 512 B | 941 | 1.63 times | 24 µs | 53 Mbit/s | 0.37 and 0.26 ms | 0.037 and 0.050 ms |
| 512 B to 1 KiB | 649 | 1.96 to 2.00 times | 14 to 26 µs | 125 to 146 Mbit/s | 0.51 to 0.75 and 0.28 to 0.40 ms | 0.051 to 0.075 and 0.044 to 0.068 ms |
| 1 to 2 KiB | 384 | 2.22 to 2.31 times | 18 to 19 µs | 236 to 321 Mbit/s | 0.97 to 1.39 and 0.46 to 0.63 ms | 0.097 to 0.139 and 0.066 to 0.085 ms |
| 2 to 16 KiB | 3,060 | 2.57 to 2.71 times | 25 to 77 µs | 439 to 582 Mbit/s | 2.2 to 9.8 and 0.83 to 3.9 ms | 0.22 to 0.98 and 0.11 to 0.48 ms |
| 16 KiB to 1 MiB | 1,648 | 3.04 to 3.44 times | 0.17 to 3.0 ms | 797 to 996 Mbit/s | 34 to 483 and 10 to 163 ms | 3.4 to 48 and 1.2 to 20 ms |
| 1 MiB and more | 324 | 2.77 to 4.91 times | 10 to 112 ms | 690 to 1,556 Mbit/s | 1.5 to 31 and 0.56 to 6.4 s | 0.15 to 3.1 and 0.07 to 0.78 s |

On answers of 4 KiB or more, level 1 compressed 160 to 340 MB a second,
and level 6 80 to 140. Level 6 arrives sooner than level 1 only on a
link slower than some 30 Mbit/s, for 2.2 times the processor time, which
the server takes from every other answer; level 3 gave 1 % fewer bytes
for 10 % more time. Below 1 KiB an answer shrinks 2 times at most, and
compression costs it 14 to 26 µs, one to two times the processor time of
a whole answer of `/health` (282,000 a second on 4 cores: 14 µs each):
it arrives sooner only on a link slower than 22 to 146 Mbit/s, by at
most 0.35 ms at 10 Mbit/s. Those answers are 63 % of the answers of the
sync and 0.25 % of its bytes. Each compression sets up zlib anew, with
256 KiB of state by its documentation: the time of a small answer hardly
grows with its size, from 14 µs for 205 bytes to 25 µs for 2.7 KiB.

The proofs, on 2026-12-05, inside 4 cores and 8 GiB, between the
indexer without compression and the same with it, each point run twice
on each side (A B B A). A client of another machine was the load tool
on the address of another interface of this machine, connecting to
`127.0.0.1`: the server sees a client that is not on the loopback.

- A client on the loopback, without gzip (the sync of a wallet at 1 to
  64 clients, `/health`, 1 and 100 full transactions, 100 balances, the
  history of an address, 100 unspent outputs) and with gzip (the sync):
  every answer of the same size on both sides, and the answers a second
  and the processor time an answer the same within the noise (the sync:
  -0.5 to +1.0 %).
- A client of another machine without gzip: every answer of the sync of
  the same size, the answers a second and the processor time the same
  within the noise (-0.2 to -0.6 %, +0.4 to +0.7 %).
- A client of another machine with gzip: every answer of every workload,
  opened, has the bytes of the plain answer; of the 13,877 answers of
  the sync, the 5,186 of 1 KiB or more are compressed, the others plain,
  and the sync sends 347 MB instead of 957. With no limit on the rate of
  the link, the server pays for it:

| Workload | Processor time an answer | Answers a second, 4 clients or more | Bytes |
|---|---|---|---|
| The sync of a wallet | 2.00 ms instead of 1.62 (+23 %) | 1,566 to 1,595 instead of 1,967 to 1,986 (-19 to -21 %) | 2.76 times fewer |
| 100 full transactions | +17 to 18 % | -16 % | 2.81 times fewer |
| 100 balances | +6 to 9 % | -5.5 to -8 % | 2.68 times fewer |
| 100 unspent outputs | +23 to 24 % | -20 to -21 % | 4.98 times fewer |

haskoin-store loses 24 % of its answers of the sync a second to
compression, on this machine. Through a link of limited rate (a proxy in
user space that delays the bytes to the rate, with no latency of its
own), one client at a time:

| Rate | Answer | Plain | In gzip |
|---|---|---|---|
| 10 Mbit/s | The sync of 5 wallets, 281 answers | 16.6 s | 6.3 s |
| 10 Mbit/s | 100 full transactions | 156 ms | 60 ms |
| 10 Mbit/s | 200,000 transactions of an address | 18.7 s | 7.2 s |
| 100 Mbit/s | The sync of 5 wallets | 1.81 s | 0.79 s |
| 100 Mbit/s | 100 full transactions | 19 ms | 9 ms |
| 100 Mbit/s | 200,000 transactions of an address | 1.92 s | 0.77 s |
| 100 Mbit/s | 200,000 unspent outputs of an address | 4.97 s | 0.95 s |
| 1,000 Mbit/s | The sync of 5 wallets | 0.36 s | 0.33 s |
| 1,000 Mbit/s | 100 full transactions | 5 ms | 5 ms |
| 1,000 Mbit/s | 200,000 transactions of an address | 0.25 s | 0.17 s |
| 1,000 Mbit/s | 200,000 unspent outputs of an address | 0.68 s | 0.35 s |

At 1,000 Mbit/s the page of 200,000 transactions arrives sooner than the
time to compress it and send it one after the other (0.11 s and 0.07
s): compression runs while the first pieces are on the link.

The page of 200,000 unspent outputs, 59.4 MB, went once to one client
through a link of 10 Mbit/s, and the server printed the live data of
its heap after each collection (`+RTS -S`). Plain, the live data stood
52 MiB above the idle server 0.6 s after the question, and fell at the
rate of the link as the bytes left: 20 MiB at 27 s, 8 MiB at 38 s. In
gzip, it stood 16 MiB above the idle server at 0.9 s, 6 MiB at 2.3 s,
and nothing at 3.6 s, while the client still received until 7.9 s:
compression reads the plain answer a piece at a time as the socket
takes the compressed pieces, and frees it as it goes, and the rest of
the 9.5 MB waited in the buffers of the sockets. No collection saw both
copies whole. The most resident memory was 214 MiB in both cases.

## The code

The indexer is a Haskell package that uses haskoin-core for the types of the
chain and haskoin-store-data for the values of the answers, the
parameters, the errors and the report of `/health`. The JSON of the large
answers is written by the indexer itself, straight into bytes
(`Web/Json`): the bytes of the encoders of haskoin-store-data, which the
tests compare on generated values, in a fraction of their time
("Through HTTP"). The small answers keep the encoders of
haskoin-store-data.

```
src/Haskoin/Indexer/
  Node/        the node's files and the node itself
    BlockFiles   pure: records of blk files, the XOR key
    UndoFiles    pure: records of rev files, their checksum, the spent outputs
    Splits       pure: whether a chain is the one of its network, by the splits of Bitcoin Cash
    Version      pure: the program and the release of the node, a refusal or a warning
    BlockTable   pure: the block records of all the files in three arrays
    HashIndex    pure: hashes in one string of bytes, a row found by its hash
    ChainMap     pure: headers to main chain, block to undo record
    BlocksFolder input/output: the files of the folder, the walk of all of them
    OpenFiles    input/output: the node's files kept open between reads, so many at most
    Rpc          input/output: the JSON-RPC of the node, with its cookie file
    Zmq          input/output: a subscriber of ZeroMQ, without a library
    Sequence     pure: the messages of the channel sequence, and a lost one
  Kernel/      the bindings of the kernels in C
    Sha256       the hashes that Haskell makes
    Scan         the scan of many blocks of a file in one call, the unmasking
    ScanRecords  the scan that fills the arrays of the records of step 2
    Sort         the sort of an array of fixed-size records by a key
    Route        the copy of each record of an array to the buffer of its bucket
    Spend        the index of the transactions of a range and the join of step 3
    Ids          the count of the ids of each bucket and the records of step 5
    Mark         the mark of the funding records whose output is unspent
    Crc32c       the CRC-32C of the groups of undo entries
  Scan/        the scan of a block
    Record       what a scan gives: a record for each transaction, the totals
    BuildRecord  the records of step 2 of the first build, as C lays them out
    AddressKey   pure: the address key of a script, with haskoin-core
    Reference    pure: the scan with the decoder of haskoin-core
    Plan         pure: the chain by block file, the memory of a task, how many at once
    Totals       pure: a block checked against the map, the totals of a scan
    Chain        input/output: every file of the chain, several at once
    Summary      pure: what one block changes
  Build/       the first build
    ScanPlan     pure: tasks, buckets and ranges from the machine and the map
    ScanFiles    the files of step 2, their records and the marker
    BucketFiles  input/output: the open bucket files of one kind
    Doubt        pure: which undo record of a doubt the chain holds
    Scan         input/output: step 2, from the map to its files
    Tip          pure: the chain of the build, and the digest of its places
    Drive        input/output: a file written safely, a read and a write at a place, the room on the drive
    Marker       pure: the first line and the end of every marker
    Step         what the steps share: their folders, their markers, a start over
    Machine      input/output: the processors, the memory and the open files
    SpendersPlan pure: the work and the memory of each range of step 3
    SpendersFiles the files of step 3, the layout of the bits and the marker
    SpendJoin    pure: the rules of the join of step 3, slowly
    UnspentBits  pure: the bits of a range
    BlocksFile   pure: the records of blocks.dat from the map and the totals
    Twins        which of two transactions with the same start of id is meant
    Spenders     input/output: step 3, from the files of step 2 to its own
    TxidsPlan    pure: the buckets and the groups of step 5 from the machine, the first id of a bucket
    TxidsFiles   the files of step 5 and the marker
    Txids        input/output: step 5, from txids.dat to the file of ids
    Tasks        tasks in threads that share a budget of memory
    Replaced     the outputs of a transaction that a later one replaced
    UnspentMark  the mark of the unspent funding records of a bucket
    AddressesPlan pure: the memory of each bucket of step 4
    AddressesFiles the files of step 4 and the marker
    Addresses    input/output: step 4, from the buckets to the address file
    FirstBuild   input/output: the whole build, its states and its events
  Files/       pure: one module for each settled file, its format, read and write
    Blocks, Txs, IdTable, Spenders, Txids, UndoGroups, Manifest
    Sorted       the blocks of a sorted file and the table of first keys
    Vlq          numbers of variable length
    Address/     the record of an address: Record, Build, Pack, Lookup, Join, Fold
  Settled/     the answers of the settled files: what the tip and the mempool join
    Index        input/output: the open index, its checks, its reads at a place, its failures
    Confirmed    the facts of the chain that the readers take, from one layer or two
    Txs          a transaction by number or by id, the outputs it spends, its spenders
    Blocks       a block as haskoin-store gives it, and its transactions
    Addresses    the record of an address, its history, its unspent outputs
  CacheFirst   input/output: reads from the page cache first, and the parts of a question tried with their bytes in memory only
  Answers      the questions of the wallet, as values of haskoin-store-data
  Networks     pure: the facts of each network, its files, its node and the blocks that prove its chain
  Options      the command line of the program
  FolderLock   input/output: one indexer at a time on a folder, by the lock of the system in two places
  Exceptions   input/output: the failures that the program catches, apart from its stops
  Managed/     the node that the indexer runs
    Choice       pure: the node that the options ask for, the question before a first start
    Room         pure: the room on the drive that a network needs
    Program      pure: which program a bitcoind is, by its --version, and which one to run
    Release      pure: the archives of Bitcoin Core and of Bitcoin Cash Node that the indexer downloads, and their hashes
    Archive      pure: one file out of a tar archive
    Fetch        input/output: the program bitcoind, found or downloaded and checked
    Command      pure: the arguments of the node
    Spawn        input/output: the start of the node's process in C, its death signal, its confinement, the wait for its end
    Confine      the confinement of the node: what the system gives, the paths of its rule, its loader and libraries
    Node         input/output: the start, the watch and the stop of the node
    Sync         input/output: the wait for the RPC of the node and for its first download
  Layers       the layers of an answer joined, and the summaries of new blocks
  Layers/      pure: the tip layer, the mempool layer, and the sorted records they keep
    Tip          the summaries of the blocks above the last settled block
    Mempool      the unconfirmed transactions, by id, spent output and address
    Packed       records of one size, sorted, in one string of bytes
  Follow       input/output: the layers kept up to date with the node's files
  Follow/
    Watch        input/output: the blocks and undo records that the files hold beside the settled ones
    Remembered   input/output: the walk of the node's files that the next start takes, and the stamps that vouch for it
    Summaries    input/output: the summaries of the blocks of the tip layer, kept in files for the next start
    Chain        pure: the chain above the last settled block, a reorganisation too deep
    Fold         input/output: the lowest blocks of the tip layer written into the settled files
    Join         input/output: the base and recent files joined into a new base
    Loop         input/output: the calls of the follower while the program serves, the folds and joins beside them
    Node         input/output: the node's messages in their order, the mempool read whole, its state
  Web/         the routes of haskoin-store that the wallet asks, over HTTP
    Limits       the bounds of a request: items, offset, questions at once
    Routes       pure: the question of a request, or the error of haskoin-store
    Answers      the answers as a record of functions, those of one value of the layers, and their source
    Health       pure: the report of /health from the layers and what the indexer knows of its node
    Json         pure: the JSON of the large answers, the bytes of haskoin-store-data written at once
    AddressText  pure: the text of an address in Base58 or Bech32, without haskoin-core's slow path
    Gate         input/output: the questions admitted and the turns of those that run, in order of arrival
    Application  the application of WAI: turns, bodies, encoding, failures to the log
  Wallet/      wallet mode
    Mode/
      File       pure: the mode file, its fields, its frame and its refusals
      Start      pure: the mode of a start, or why it is refused
      Folder     input/output: the mode file read and written, one change at a time, the test of hard links
      Question   pure: the question before the first sync, and the one of a node folder of another
    Kept         input/output: the accounts that the index keeps, and the chains that it follows of them
    Node/
      Kind       pure: what wallet mode does with a node, by its own setting, or why it refuses it
      Prune      pure: the height to which the indexer prunes a node, and the node's answers
      Ceiling    pure: when the indexer turns the network of a node off, and on again
      Calls      input/output: the calls of the RPC that these decide, and the flag of the mode file
app/           the program
  Main           the mode of a start, the signals
  Lines          the lines that it says, warns, logs and asks, each written within a second or given up
  NodeStart      the locks of the folders, the node that it runs up to its start, the version of a node
  Serve          the server beside the work that keeps its answers up to date, and their stop
  WholeIndex     the whole index: the first build with its progress, the follower
  WalletMode     wallet mode: its accounts, its questions, the follower of the wallet index
  Progress       the lines of the first build
cbits/         the kernels in C: SHA-256, CRC-32C, scanner, router, sort, join, ids, mark; the room on a drive, reads past the cache and from it only, the start of the node
bench/         tools of the developers: the scans, the steps of the build and the answers, measured
vendor/        packages of Hackage with a fix that no release has yet, linked by stack.yaml: recv
```

Pure code and input/output are apart. The formats, the block summary, the
tip layer, the mempool layer and the join of the layers are pure functions.
Input/output is in thin modules: read a range of a file, write a file from
start to end, listen to the node.

### The kernels in C

Haskell is the language of the indexer. Eight small parts of the first build
do almost all of its processor work, and they are written in C. I call them
kernels. Cabal and Stack compile C files of a package with no other tool, as
haskoin-store does for its own.

- **SHA-256.** The `crypton` library that haskoin-core uses has no code for
  the SHA instructions of the processor. I checked its compiled code. The
  kernel asks the processor once, at run time, whether it has them, and
  uses plain C when it has not. A hash of a message of one block, such as
  an output script, takes about 33 ns on the development machine, of which
  14 ns are the instructions of the compression. The header of the kernel
  says what was tried to make it shorter, and why it was not kept.
- **CRC-32C.** The check of each group of undo entries ("The settled
  files"). As for SHA-256, the kernel asks the processor once whether it
  has the instruction of SSE 4.2 for it, compiled with an attribute of
  the function and not with an option of the compiler, and uses a table
  in plain C when it has not. The scanner of step 2 calls it, and a
  question calls it through a binding of its own.
- **The scanner of step 2.** It takes one block file and its undo file in
  memory, and fills arrays with the records of step 2: the place, the start
  of the id and the whole id of each transaction, the spend records, the
  funding and history records with their address keys, the totals of each
  block with its fees, and the place and the CRC of each group of undo
  entries. It reads the format as Bitcoin Core does, and refuses what
  Bitcoin Core refuses. It checks the undo record against its block: the
  checksum, the count of the transactions and of the inputs of each, the
  heights and the amounts. It computes the merkle root of each block from
  the ids, and a block with a root that is not the one of its header leaves
  no record. A second scan of the same code computes the ids only, and a
  third scans one transaction alone, for a raw transaction asked by its id
  ("Against haskoin-store"). With that scan, every merkle root of the whole
  of mainnet, 978,161 blocks, was the one of its header, and the 787 GB of
  the chain took 8 minutes of one core in the kernel: 1.6 GB a second for
  one thread. The scan with records agrees with the Haskell reference on
  147,981 blocks of 48 files of mainnet, from 2009 to 2026, and one thread
  scans about 1 GB a second.
- **The router of step 2.** It copies each record of an array to the
  buffer of its bucket: by the first bits of the address key, in ranges of
  the same width, or by a table from the height to its range. It stops when
  a buffer is full, and its caller writes that buffer and calls again. I
  added it to the three kernels of the first design when the scan showed
  11 billion records to route.
- **The sort of steps 4 and 5.** It sorts an array of fixed-size records in
  place, by a key that is a range of bytes of each record, compared as
  unsigned bytes. So a number in a key is written with its most significant
  byte first. It is a radix sort from the first byte of the key, and needs
  no memory but its array. On one core it sorts 29 to 42 million records a
  second, 5 to 9 times as many as `qsort` of the C library: about 5 minutes
  of one core for steps 4 and 5 together. A version with a second buffer
  was at most 1.3 times as fast for twice the memory, and was rejected.
  Since 2026-12-02, the pass that moves the records asks the processor to
  fetch the next places of each group ahead, and each record size of the
  build has a copy of the sort of its own. On the four largest buckets
  of step 4 of mainnet, 16 to 18 million records each, 4 at once on 4
  cores, the funding records sorted 4 to 7% faster and the history
  records 9 to 13% faster, with the same bytes. Steps 4 and 5 alone, A B
  B A, with the nodes stopped:

  | | Before | After |
  |---|---|---|
  | Step 4, 4 cores and 8 GB: time | 185 and 190 seconds | 175 and 181 seconds |
  | Step 4, 4 cores: time of the threads in the sort | 366 seconds | 330 seconds |
  | Step 4, 24 cores: time | 61 and 72 seconds | 61 and 77 seconds |
  | Step 4, 24 cores: time of the threads in the sort | 575 and 557 seconds | 473 and 476 seconds |
  | Step 5, 4 cores: time | 42 and 41 seconds | 45 and 40 seconds |
  | Step 5, 4 cores: time of the threads in the sort | 53 and 54 seconds | 48 and 47 seconds |

  The load average was 2 to 6 before the runs inside 4 cores, and rose
  from 4 to 27 over the runs on 24 cores, where the reads of the buckets
  decide the time of step 4.

- **The join of step 3.** It puts the transactions of a range of heights
  in a table by the first 8 bytes of their id, then writes the spender of
  each spend record at the place of its output, 16 records at a time so
  that the processor fetches their memory together. It refuses each record
  that does not fit the chain. The loop was first written in Haskell and
  measured on mainnet: the join took three quarters of the time of the
  threads, and step 3 took 99 seconds inside 4 cores, against 59 with the
  kernel.

- **The ids of step 5.** Two loops: one counts the starts of ids of each
  bucket, the other writes the record of each start, with its transaction
  number, at its place in the array of its bucket. On one core the first
  counts 1.5 to 2.1 billion starts a second, and the second makes 360 to
  660 million records a second.

- **The mark of step 4.** It sets the top bit of the amount of each
  funding record of a bucket whose output has its bit of step 3 set. It
  knows the first transaction number and the first output number of each
  block, and no format of the index.

Four rules keep the C small and safe:

1. **One call does a lot of work.** Haskell calls a kernel once for a file
   or a bucket, never once for a transaction. The cost of a call then does
   not count, and the data stays in memory that the garbage collector does
   not manage.
2. **A kernel knows no format of the index.** It reads the node's formats
   and writes plain fixed-size records. Haskell alone reads and writes the
   settled files, so each format has one implementation.
3. **A kernel does no input or output and keeps no state.** It works on the
   buffers it is given. Haskell opens the files, runs the threads and
   decides the order of the work.
4. **Haskell says what each kernel must do.** A slow, pure Haskell function
   does the same work with the decoder of haskoin-core. A test compares both
   on the same blocks, and the C is also run under the address and
   undefined-behaviour checkers of the compiler.

The kernels read only the files of the user's own node. The code that reads
requests from the network is Haskell.

One more C file is no kernel: `haskoin_indexer_room.c` asks the system the
room on a drive (`statvfs`), which no Haskell library of the package gives:
the `unix` package has no binding for it. The join of base and recent asks
it before it writes a second copy of the base files ("Following the
chain", "A join of base and recent"). Nor is `haskoin_indexer_spawn.c`,
the start of the node, which must run between a fork and an exec, and
confines the node there ("The node that the indexer runs", "The start,
in C", "The confinement"). Its check under the sanitizers runs real
children.

The encoding of the address records in step 4 is Haskell, as rule 2 asks.
It was measured: 13 to 18% of the time of the threads of step 4, once it
allocated nothing for a record. A loop moves to C only when a measurement
shows that it limits the build.

## Tests

- **Scanner against haskoin-core**: the same ids, inputs and outputs, on
  blocks of every kind (before and after SegWit, a coinbase, a transaction
  with thousands of outputs).
- **Undo records**: each undo record of Bitcoin Core ends with a checksum
  of the record and of the hash of the previous block. The indexer checks
  it for every block it reads. A record that is paired with a block of
  another parent cannot pass. The checksum does not tell two blocks with the
  same parent apart: edge case 4.
- **Build against fold** (build-order step 4): an index built at once
  over N blocks answers the same as an index built over fewer blocks and
  then followed up to N, through the tip layer and its folds. On the
  regtest chain, an index built at height 200 and followed to 240, with
  folds of 12 blocks, gives every answer of an index built at 240, and
  its flat files are those of an index built at the height of its last
  fold, byte for byte. Reorganisations from copies of the node's files cut
  at earlier points, the refusals, a fold stopped after each of its
  steps, and a start that another thread stops while it folds are
  checked the same way. On mainnet, an index built at 977,940
  and one built at 977,076 were followed to 978,184, with one fold and
  with 7 folds of 144 blocks, and compared with the index built at
  978,084: `txs.dat`, `spenders.dat` and `blocks.dat` are the same byte
  for byte, and 4,138 questions get the same answers, with the tip layer
  and from the settled files alone. The questions sample the blocks, the
  transactions of 12 blocks, the transactions that they spend and 3,000
  of their addresses; not every address is asked. The file of undo
  groups came later. The index built at 978,084 is the one that the
  program before wrote, byte for byte, and its `undo-groups.dat`, which
  the scanner in C computes, is the file that a throwaway program
  computed with the walk of the entries and the CRC in Haskell
  (`Node.UndoFiles.entryOffsets`, `Kernel.Crc32c`). A fold of 144 blocks
  of that index to 978,228 wrote the file that the throwaway program
  computes for that height. The table of ids came later still: on
  regtest the folds write the `ids.dat` of the first build, also from
  summaries that a restart read from their files, and the repair of a
  fold stopped after each of its steps cuts it back to the table of the
  index before the fold. On mainnet, an index built at 977,940 and
  followed to 978,184 folded 144 blocks, and its five flat files are
  those of the index built at 978,084, `ids.dat` included, byte for byte.
- **Join against build** (build-order step 6): on the regtest chain, the
  join of base and recent after the folds to 224 writes the file of ids,
  the address file and their tables of an index built at 224, byte for
  byte, also with parts of one block each; its manifest is the one of
  that index but for the names of the base files, and the flat files do
  not change. A join stopped after each of its steps, a join without
  room and a join that fails leave an index that answers as before, and
  the next start leaves only the files of the manifest and the folder
  `follower`. A question that took the layers before the join answers
  from the files before.
- **Spends of a later transaction in the same block** (`IdOrderSpec`): on
  the regtest chain of Bitcoin Cash Node, the first build, a follower
  whose tip layer holds blocks 117 to 130 and a follower that folded
  blocks 117 to 128 give each output of blocks 117 to 119 the spender
  that the node gives, each input its amount and its address, and each
  address its transactions and unspent outputs of blocks 117 and 119.
  Both followers, and a join after the fold, answer every question as
  the first build, and the fold and the join write its files. The
  regtest chain of Bitcoin Core cannot show this: no transaction there
  spends one after it (edge case 8).
- **Restart against start** (`Follow.RememberedSpec`): on the regtest
  chain, a restart that takes the walk and the summaries of the start
  before walks no file and summarises no block, and answers every
  question as that start. A file of the node that grew, or that was
  written again with its time of change set back, is walked again; so
  is every file that changed within the window before the stamp. A
  remembered walk cut short, with a changed byte, of another folder of
  the node or of another table of blocks, gives a walk of every file,
  and a table whose places changed is still refused. A summary file with
  a changed byte is summarised again and written again as it was. On
  mainnet, a restart at 978,327 answered 4,295 questions as a start with
  no folder `follower` ("Measured" of "Following the chain").
- **Answers against haskoin-store** (step 3): `bench/check/store_compare.py`
  makes a regtest chain, serves it with a real haskoin-store and with the
  indexer, and asks both the same requests; "Decisions for you", decision
  4, gives the result. Both servers follow the chain while it grows, and
  the indexer folds once. Three stages of unconfirmed transactions
  follow, with `/health` and `POST /transactions`. With `--chain bch`,
  the same runs on a regtest node of Bitcoin Cash Node, on the chain of
  the test data of Bitcoin Cash, with each address in every form that
  haskoin-store reads, and five stages that move tokens, two of which
  end with no message of the node. `bench/check/hw_trial.py` then runs
  `hw` against the servers that a run kept. The test suite pins
  each route on the regtest data (`WebSpec`), and the routes and the loop
  of a follower (`Follow.LoopSpec`): a block of the tip layer, a block
  that joins at a wake, a block that joins during a fold beside the
  calls, each kind of failure, and a stop during a fold that the next
  start repairs.
- **The mempool** (step 5): the messages that a regtest node of Bitcoin
  Core 32.1 published for each case (`test/data/sequence`) are read as the
  node meant them (`Node.SequenceSpec`). The ZeroMQ subscriber talks to a
  server of ZMTP in the test (`Node.ZmqSpec`), and the reading of the RPC
  is checked on answers of a regtest node (`Node.RpcSpec`). The mempool
  layer and its join into each answer are checked against values worked
  out by hand from the rules of haskoin-store (`Layers.MempoolSpec`,
  `AnswersSpec`), and a follower takes out of the mempool the
  transactions that a new block confirms or conflicts with (`FollowSpec`).
  haskoin-wallet was then run against the indexer with no proxy, on
  regtest and on mainnet: decision 4.
- **Answers against the node and the bytes of the chain** (step 3): on the
  regtest chain, each answer of the settled files is compared with what
  the node says in `chain.json`, and each kind of damaged file gives its
  failure. On mainnet, `bench/check/answers_check.py` parses the blocks
  itself and checks the answers of 25 blocks, from the first ones to the
  last settled one: 42,499 transactions against their bytes, 9,633
  inputs and 280 spenders against the bytes of the other transaction,
  the balance, history and unspent outputs of 50 addresses against their
  transactions, raw transactions, and the two repeated coinbases. That an
  output is unspent, and that a history is complete, is not checked
  there: it rests on the checks of the first build.
- **Totals against the node** (step 2): the count and the sum of unspent
  outputs must match what `gettxoutsetinfo` reports, once the outputs that
  the node never stores are set apart: a script that starts with
  `OP_RETURN` or has more than 10,000 bytes, the coinbase of the first
  block, and the two coinbases of 2010 that a later one replaced (edge
  case 6). `bench/check/totals_check.c` shares no code with the indexer.
  It maps the chain from the node's block files, parses every block,
  checks its merkle root, and sums the outputs that `spenders.dat` leaves
  unspent. It fails on a spender that no chain allows: before the block
  of its output, or the transaction of the output itself. It counts apart
  the spenders before their output in its block, which only a block of
  Bitcoin Cash has (edge case 8): the files of both chains have the same
  magic bytes on mainnet and on regtest, so it cannot tell which rule
  holds. On mainnet at height 978,084, its numbers are those of
  `gettxoutsetinfo none 978084` of the node, with `coinstatsindex`, to
  the satoshi:

| | The node and the index |
|---|---|
| Hash of the block | `0000000000000000000105d18302f3dae1bd5f77b364c43700dad839a13a8819` |
| Unspent outputs (`txouts`) | 162,493,261 |
| Their amount (`total_amount`) | 20,118,785.47272472 BTC |
| Never stored, up to the block (`total_unspendable_amount`) | 230.15227528 BTC |
| Block 978,084: the outputs it spends, its coinbase, its other outputs, never stored | 1,741.63904228, 3.13541080, 1,741.62863148 and 0 BTC |

The amount never stored is 50 BTC of the first block, 100 BTC of the
replaced coinbases, 51.19382624 BTC of unspendable scripts and
28.95844904 BTC that miners did not claim. The node gives only the sum,
and it is the subsidies of all the blocks less the amount of the set, so
it adds no check to the amount. A check of each block adds one: the
outputs that `spenders.dat` says a block spends are one for each of its
inputs, and their amounts less its outputs are the fees of `blocks.dat`,
which come from the undo data. A spender moved to another block leaves
the totals as they are, and fails this check in both blocks. Every block
passed it. The address file holds 159,858,066
of the unspent outputs, 18,401,631.51921205 BTC, and the 2,635,195
others, 1,717,153.95351267 BTC, have no address.

- **The table of ids against the blocks**: on the regtest chain, the
  scanner gives each transaction the id that the node gives in
  `chain.json` (`Scan.RecordCases`), and step 2 writes it at 32 times its
  number (`Build.ScanSpec`). `bench/check/ids_check.py` shares no code
  with the indexer: it maps the chain from the node's block files, parses
  sample blocks (the first and the last, one in each sixteenth of the
  chain, the three with the most transactions and, on mainnet, the
  blocks of the two pairs of coinbases with the same id), checks the
  merkle root of each, and compares the id of each transaction with its
  record of `ids.dat`. It passes on the regtest index, and fails when one
  byte of the table is changed. On mainnet at 978,084 it checked 68,445
  transactions of 24 blocks, the block of 12,239 transactions at 367,853
  among them, with no failure, and found the same 32 bytes at the two
  numbers of each pair of coinbases with the same id. It took 4 minutes
  with the node's files out of the cache.
- **The answers that read the table of ids**: `countedIndex` pins their
  reads on regtest (`AnswersSpec`): the 260 transactions of an address
  are one read of the table and no read of a transaction, a block with
  every id one read of the table beside its coinbase, the spender of an
  output one read of the table. `Settled.TxsSpec` pins the runs of
  numbers that share a read and the refusal of a number past the chain,
  and `FollowSpec` the ids of numbers on both sides of the last settled
  block, through the tip layer.

### The trial on testnet4

The first trial on a public chain with payments: testnet4, beside a node
of Bitcoin Core 32.1 on the same machine, with the release build and the
option `--net btctest4` alone, which finds the node's files, its RPC and
its ZeroMQ channel. The chain held 164,068 blocks at the first build,
14,953,122 transactions and 57,486,719 outputs, in 94 block files and
13.8 GB. The node's best block was 164,167, so the index took blocks 0
to 164,067.

**The first build.** Each run started from an empty folder, with the
node's files dropped from the page cache, while the node ran. The small
machine is the scope of "The build as one run". There were eight runs on
each machine, with the ways of `malloc` that "The build as one run"
compares, which changed neither the times nor the most memory. The load
average before the runs was 0.7 to 4.1.

| | 24 cores | 4 cores, 8 GB allowed |
|---|---|---|
| Map | 0.7 seconds | 1.3 seconds |
| Reading the blocks (step 2) | 5.4 to 6.8 seconds | 5.9 to 6.1 seconds |
| The spenders (step 3) | 1.6 to 2.3 seconds | 1.1 to 1.2 seconds |
| The ids (step 5) | 0.3 to 0.4 seconds | 0.3 seconds |
| The addresses (step 4) | 1.7 to 1.9 seconds | 2.9 to 3.0 seconds |
| Whole build | 10.1 to 12.2 seconds | 11.7 to 12.1 seconds |
| Most memory | 5.0 to 5.4 GiB | 1.35 to 1.47 GiB |
| Memory of the program after the build | 375 MiB | 241 MiB |
| Room on the drive at the peak | 2.82 GiB | 2.82 GiB |

The memory after the build is that of the build with one arena, which
gives back what `malloc` holds free at its end ("The build as one run").
Three builds at 164,067 wrote the same bytes, on 24 and on 4 cores, and
so did the two builds of each way of `malloc`, at 164,074 to 164,076.
The index at 164,067 is 992,266,613 bytes: 431.5 MB of addresses, 229.9
MB of `spenders.dat`, 179.4 MB of ids, 119.6 MB of `txs.dat`, 29.5 MB of
`blocks.dat`, and 2.2 MB of the tables of the two sorted files.

**Totals against the node.** At 164,067, `totals_check` gives the
numbers of `gettxoutsetinfo none 164067` to the satoshi:

| | The node and the index |
|---|---|
| Hash of the block | `0000000000eb340809f2101740ce4ba79cf7c391eb5be462d6525205d56e39fa` |
| Unspent outputs (`txouts`) | 14,304,891 |
| Their amount (`total_amount`) | 7,256,200.89461911 BTC |
| Never stored, up to the block (`total_unspendable_amount`) | 947,199.10538089 BTC |

The address file holds 14,293,272 of the unspent outputs,
7,256,000.72151861 BTC, and the 11,619 others, 200.17310050 BTC, have no
address. The amount never stored is 50 BTC of the first block,
946,899.06224078 BTC of unspendable scripts, which testnet4 burns in
large amounts, and 250.04314011 BTC that miners did not claim.

**Answers against the bytes and the node.** `answers_check.py`, with
`--network btctest4`, checked 27 blocks from the first one to the last
settled one: 2,954 transactions against their bytes, 264 inputs and 159
spenders against the bytes of the other transaction, 30 raw
transactions, and 25 addresses: no failure. `bench/check/node_check.py`
asks the running program and the node's RPC: each block of a list
against `getblock`, each of its transactions against `getblock HASH 3`,
with the amount and script of each spent output from the node's undo
data, and 40 addresses that the blocks pay against `scantxoutset`. On 14
blocks of the settled files and of the tip layer, 2,709 transactions,
5,002 inputs and 40 addresses: no failure.

**A fold.** A second program served an index built with 242 blocks in
its tip layer, `first-build --unsettled 242`, so that its second new
block made a fold of 144 blocks. It folded at the arrival of block
164,169, and settled the blocks up to 164,069. Its `txs.dat`,
`spenders.dat` and `blocks.dat` are then those of a first build at
164,069, byte for byte, and the totals at 164,069 are those of the node.
The bench `answers` gave the same answers from both indexes for 146
blocks around the fold with their 9,122 transactions, and for 60 of
their addresses, and `node_check.py` on 8 blocks on both sides of the
fold found no failure. The program with one arena ("The build as one
run") folded 144 blocks at its start, from an index with 250 blocks in
its tip layer: its flat files are those of a first build at 164,070,
and it held 374 MiB at most.

**Following.** The program followed the node from 00:32 to 04:05
on 1 December 2026, through blocks 164,168 to 164,194, and started
again four times on the built index, for new builds of the program: each
start read the node's whole mempool, 14 to 77 transactions, within the
second. Most blocks of testnet4 came every 20 minutes and held the
coinbase alone. The blocks with transactions came every one to two
hours, at a higher difficulty, three times with four or five empty
blocks right behind them in the same two seconds, dated up to 2 hours
ahead (edge case 20). A watch compared the program with the node:
every 20 seconds the best block, at each new block the last 30 heights
by hash, every hour the last 300, and every 10 minutes `/health` and the
mempool against `getrawmempool`. Every check agreed: the same blocks,
`/health` 200, no transaction of the node's mempool missing and none left
over. The node did not reorganise. The program held 329 to 338 MiB after
each start on the built index, and no more after hours. The program of
the fold followed beside it from 00:42 to 04:05, and held 328 MiB at the
end. The node gave the
version 320100, `/Satoshi:32.1.0/`, so the program wrote no line on it
(decision 2). `node_check.py` found no failure in two more runs, on
blocks of the files and of the tip layer: 9 blocks, 357 transactions and
1,999 inputs, then 3 blocks, 157 transactions and 485 inputs, with 40
addresses each time.

**A wallet.** A wallet of `hw` held test coins of the user: 100,000 and
75,020 satoshis to its first address, confirmed at 164,169. Through the
indexer alone, `hw` synced, and published T1, which paid 30,000 to a new
address of the wallet and 68,872 of change, for a fee of 1,128 (141 vB ×
8 sat/vB), then T2, which spent the unconfirmed change of T1: 20,000 and
47,744 of change, for the same fee. Both confirmed in block 164,181. At
each stage, unconfirmed and then confirmed, the balances and unspent
outputs of the five addresses of the wallet were those worked out by
hand by the rule of haskoin-store, on both programs, and each unspent
output was unspent at the node. `hw sendall` then sent every coin back to
the user: 172,764 satoshis less a fee of 2,512 (314 vB × 8 sat/vB),
170,252 in one output, in transaction
`4047fc3c8f6935a67b009a5f08698356929ee4fef7fc572e4d79eb0ae6cc2130`,
confirmed in block 164,190. The node then had none of the outputs of the
wallet unspent, and `hw` showed no coin. A transaction that the wallet
had signed before, on an output that the return spent, got 400 and the
reason of the node: `A node refused the transaction:
bad-txns-inputs-missingorspent`. Neither the indexer nor `hw` showed it
afterwards.

## Edge cases the design handles

1. Blocks are not in chain order in the files, and the files hold blocks
   that are not in the main chain. Step 1 finds the place of every block of
   the main chain. The others are skipped.
2. Block files are XOR-masked since Bitcoin Core 28. A node without
   `xor.dat` has a key of zeros: Bitcoin Core before 28, and Bitcoin Cash
   Node. A key of zeros masks nothing, and the readers do not pass over
   the bytes: on testnet4 the pass took 1.83 s of the 7.9 s of processor
   time of a scan of the block files, summed over its 24 workers.
3. The node reserves space ahead in its files, so a file can end with zero
   bytes. The node does not mask them: once the file is unmasked, they read
   as the key repeated, not as zeros. The reader stops at the first record
   that does not start with the magic bytes of the network's files or does
   not fit in the file. A file that the node has left for the next one ends
   exactly at its last record. A record that passes the end of its file is
   refused, and bytes that are neither a record nor reserved space are
   reported. The magic bytes of the files are not always those of the
   network's messages, which haskoin-core keeps: Bitcoin Cash Node writes
   those of Bitcoin in its files, `f9beb4d9` on mainnet, where its messages
   start with `e3e1f3e8` (`Haskoin.Indexer.Networks`).
4. An undo file holds its records in the order in which the node first
   connected the blocks. This is not the order of the block file. It holds
   the records of blocks that left the main chain, and no record for a block
   that was never connected. A record does not name its block. The pairing
   has two rules, and neither needs to know the main chain:
   - When all the blocks of a block file are on one chain, the records of
     its undo file belong to its lowest blocks, in height order, because the
     node connects a block only after the block before it. No undo data is
     read. Every file of a mainnet node that was synced once is paired this
     way.
   - Any other undo file is read whole. A record belongs to the block whose
     parent makes its checksum right and whose count of transactions fits.

   Whoever reads an undo record checks its checksum. If it fails in a file
   that was paired by order, the file is paired again by the second rule.
   The checksum cannot tell apart two blocks of one file with the same
   parent and the same count of transactions. When their records are the
   same bytes, either record is correct for both. When they are not, the
   map lists the blocks as a doubt with each record they can have. Step 2
   of the first build settles it: it tries every record of the doubt on the
   block, and the scanner refuses a record that has not one output for each
   input. When the scanner accepts several records that differ, the chain
   decides: the block at the height that the undo data names must hold that
   output, with that amount and that script. A doubt that no record
   settles stops the build. Step 2 writes the record that it chose for each
   such block to a file, so that `blocks.dat` names the right undo data. Such a doubt needs two rival blocks with the
   same count of transactions in one file, so it is rare.
5. The first block has no undo record. A coinbase has no entry in the undo
   record of its block.
6. Two coinbase transactions of 2010 have the same id as two earlier ones.
   The `txids` file returns the later one, as the node does. The spend
   records carry the height, so they name the right one. None of the four
   outputs is spent. The node counts the later output of each pair only:
   the earlier one was replaced in its set of unspent outputs. Step 3
   leaves the bit of the earlier ones as unspent. Step 4 does not count
   them, and needs no constant of mainnet for that: step 5 notes the
   transactions that share the first 8 bytes of their id, step 4 reads
   their whole ids in the node's files, and the outputs of the earlier
   transaction of a pair with the same id are not unspent. On mainnet the
   two outputs pay to a public key, which has no address, so the address
   file is the same with or without this rule. The table of ids has the
   same 32 bytes at the two numbers of a pair, so the blocks of the four
   coinbases, with every id and with their transactions, and the two ids
   in full, give the same bytes as when each id was hashed from the
   block file (checked on mainnet on 2026-12-04).
7. Two transactions can share the first 8 bytes of their id. A lookup reads
   the transaction and compares the full id. In step 3, the height tells
   them apart. When it does not, because both are in one block, the step
   reads that block and the block of the spender in the node's files and
   compares the full ids with the one that the input of the record names. Mainnet has no such pair up to height 978,169.
8. An input can spend an output of its own block: of a transaction before
   it, and on Bitcoin Cash also of one after it. Since November 2018
   (height 556,767) a block of Bitcoin Cash has its transactions after the
   coinbase in the order of their ids, and the node adds all the outputs
   of a block before it spends any. The undo data covers the first build,
   whose step 3 looks at every transaction of the block. At the tip, the
   lookup also searches the blocks in progress, each of their
   transactions but the spender: a transaction cannot spend its own
   outputs, since its id is a hash of its inputs. One rule serves both
   chains. On Bitcoin, a transaction after the spender is found only when
   it shares the first 8 bytes of its id with the one that is spent, and
   the whole ids tell them apart (edge case 7). The regtest chain of
   Bitcoin Cash Node has 281 such spends, in blocks 117 to 119: the first
   build, the tip layer, a fold and a join of these blocks give the
   answers that the node's description of the chain gives
   (`IdOrderSpec`).
9. An address that appears several times in one transaction has that
   transaction once in its history, and each output in its unspent outputs.
10. The undo files store the three oldest kinds of script in a short form:
    pay to public key hash, pay to script hash and pay to a public key. For
    an uncompressed public key they keep x and the parity of y only, so the
    full script needs a square root modulo the prime of the curve. The full
    script is computed again when a transaction is served.
11. On Bitcoin Cash, the script field of an output can start with a
    token prefix: the byte 0xef, a category of 32 bytes, a byte of flags,
    then a commitment, an amount of tokens, or both. The address key comes
    from the locking script after a valid prefix, as haskoin-core 3.0.0
    (`scriptToAddressBS`) and Bitcoin Cash Node do: an output with tokens
    has the address of its locking script. A field whose prefix is not
    valid, such as `ef00` or a commitment longer than the field, is a
    script like any other, with no address. The scanner kernel in C
    parses the prefix by the rules of haskoin-core (the header of
    `cbits/haskoin_indexer_scan.h`), only on the networks of Bitcoin Cash
    (`Haskoin.Indexer.Networks.hasTokens`): on Bitcoin the same bytes are
    a script with no address. The tests compare the kernel with
    haskoin-core on generated fields, valid and not, and on every block
    of the regtest node of Bitcoin Cash Node, before and after the
    activation of tokens. The scanner sets bit 62 of the amount of the
    funding record of such an output, and of the spent output in the
    summary of a block of the tip layer ("The settled files").
    `/address/unspent` gives the whole script field of an output, as
    haskoin-store does. For an output with no mark, that is the script of
    the address, with no read. For a marked output, `unspentsOf` of
    `Haskoin.Indexer.Settled.Addresses` reads its transaction from the
    node's block, one read for the outputs of one transaction, and checks
    that the field holds tokens and the script of the address. A page of
    200,000 outputs with no tokens reads no block. The JSON of an output
    with tokens has its `token` field, and the plain CashAddr of its
    locking script, as haskoin-store-data 4.0.0 writes them. A
    token-aware address (CashAddr of type 2 or 3) has no key, as in
    haskoin-store, which keys its tables by the address as asked: no
    transaction, no unspent output and a zero balance.
12. A pruned node is refused at the start. A node that was reindexed has
    its blocks at other places, with the same hashes. The first build sees
    it by the digest of the places in the marker of step 2 ("The build as
    one run"), and builds everything again. An index that is complete is
    refused at its start, and left as it is: its open finds that the
    node's files no longer hold its last settled block at its place
    (`checkNode` of `Haskoin.Indexer.Settled.Index`), or the first walk of
    the follower finds it for another settled block
    (`Haskoin.Indexer.Follow.Watch`).
13. A block that the node announced can be incomplete in the files for a
    moment. The walk of a file reads only the start of a record, so it
    cannot see that. Whoever reads a block checks that its header has the
    hash that the map gives, and checks the checksum of its undo record.
    When a check fails, the indexer reads again after a short wait. The
    scan gives a second proof: the merkle root that it computes from the
    ids must be the one of the header in the map. It proves every byte of
    the block but the witnesses, which no id covers. The follower of the
    chain walks only records that end inside their file, and stops at
    bytes that are not yet a record, where its next walk starts. A block
    whose scan fails ends the call with `BlockRefused`, the layers stay
    as they were, and the next call reads the block again.
15. Two rival blocks with one parent and one count of transactions in one
    block file can have undo records of the same bytes; the regtest chain
    of the tests has such a pair. Either record is then correct, but the
    first build names the record that the order of the file gives, and the
    follower names the same one ("Following the chain"), so that the
    flat files are the same byte for byte. When the records differ and
    the scan accepts both, the follower refuses the block, where the first
    build asks the chain (edge case 4).
16. Two blocks with the same work: without a best block that the node
    names, the follower takes the first in the files, as the map of the
    first build does. The node names its best block in step 5, which
    settles the tie as the node did.
14. Bitcoin Core before version 0.15 wrote undo records that give no height
    for most spent outputs, and the node never writes its undo files again.
    Step 3 of the first build needs the height. So the indexer refuses a
    node whose undo files still hold such records, and asks for a
    `-reindex` of the node. The scanner has a status of its own for a spent
    output with no height.
17. The node drops the messages of its `sequence` channel that a slow
    subscriber does not read, a thousand behind, and a connection can
    end. The counter of the messages shows a gap, and a new connection
    knows nothing of what came before, so the indexer reads the whole
    mempool again in both cases. The mempool changes while it is read:
    the list gives the sequence of the next change, and a message below it
    is in the list already. A transaction of the list that left the
    mempool before its request is left out, and its `R` or its block
    comes after ("The mempool and the node").
18. The drive has no room for a join of base and recent, which writes a
    second copy of the base files before it deletes the first: 67 GB on
    mainnet. The join asks the room first, and needs 1 GiB more than its
    files, so that the node, which stops below 50 MB, keeps room for its
    blocks. Without the room it writes nothing, the log says what it needs
    and what is free, and the index goes on with its recent files. The
    next fold, about a day later, tries again.
19. A follower that cannot open its index after a fold or a join keeps
    the index before, while the manifest on the drive names the new
    files. The next fold then starts from the manifest before. The files
    that the manifest on the drive names are never deleted, nor any file
    when that manifest cannot be read: the follower deletes only the
    sorted files that neither manifest names. Its next fold names the
    files that it keeps, and a crash at any point leaves a manifest whose
    files are all there.
20. The time of a block can be up to two hours ahead of the clock, and
    before the time of its parent. On testnet4 both are common: 33 of 300
    blocks had a time before their parent's, by up to 100 minutes, and
    the best block was 116 minutes ahead. The indexer orders the blocks
    by their height and never by their time, so it takes them as they
    come. `/health` then gives the best block a negative age, as
    haskoin-store does, and counts it as new.
21. Another version of the indexer built the index, in another version
    of the format of its files. The first line of the manifest gives the
    version. The first build leaves such an index as it is, and the
    program stops with a reason that asks to build it again: it never
    builds over the user's files, nor answers from files that it reads
    wrongly. Until the first release, a change of format keeps the
    version; after it, each change of format changes it.
22. The node's undo files change under the index, by a reindex or a
    damaged drive, at a byte that a full transaction reads. The settled
    path reads only the group of its entry, which the checksum of the
    node does not cover: the CRC-32C of the group, which the first build
    took from proven bytes, refuses it. A changed byte of the undo data
    outside the groups that a question reads, such as the count of the
    entries or the checksum, is found by the questions that read the
    whole undo data: the transactions of a block, and the tip layer.
23. A file of the node is deleted or replaced while the indexer keeps it
    open for its reads ("The node's files kept open"): each read asks the
    count of its names, and a file with none is closed once no read uses
    it, and opened again by its name, as if it had never been kept. A
    sweep closes in turn such files that no question reads any more. A
    file that the node rewrites in place, as a reindex rewrites its undo
    files, is the same file: its new bytes are read, and the checks of
    edge case 22 apply.
24. A node of the other chain. Bitcoin and Bitcoin Cash were one chain up
    to block 478,558. Bitcoin Cash Node writes the files of Bitcoin Core,
    with the magic bytes of Bitcoin, in the same folders, and its first
    block is the one of Bitcoin, on regtest too: the readers would map its
    files as a chain of Bitcoin. The indexer refuses such a node twice.
    At its start, it asks the node its name (`getnetworkinfo`), and stops
    on a program of the other chain: Bitcoin Cash Node for a network of
    Bitcoin, Bitcoin Core for one of Bitcoin Cash
    (`Haskoin.Indexer.Node.Version`). A program that it does not know,
    such as Bitcoin Knots or Bitcoin Unlimited, gets the warning of
    decision 2 and goes on. Then the files prove their chain by the blocks
    where the chains split (`Haskoin.Indexer.Node.Splits`): the chain of
    Bitcoin must not hold block 478,559 of Bitcoin Cash, and the chain of
    Bitcoin Cash must hold its blocks 478,559, 556,767 and 661,648, its
    first blocks after its splits from Bitcoin, Bitcoin SV and eCash
    (from the checkpoints of Bitcoin Cash Node 29.2.0, confirmed on a node
    of Bitcoin Cash). The first build checks the chain that it maps,
    before its first step, and each start checks the chain of the index
    and of the node's newer blocks. A chain that ends below a height
    proves nothing there, and passes: its blocks are those of both
    chains. The follower does not check each new block: a node passes a
    split while it is followed only in its first download, and the next
    start checks it. The chains of regtest have no split, so only the name
    of the node tells them apart. A node whose RPC does not answer at the
    start is asked its name every second while the indexer serves
    (`watchFacts` of `Haskoin.Indexer.Follow.Node`), and the follower ends
    on the same refusal, which stops the program: on regtest, the indexer
    serves the files of such a node until its RPC answers, with the
    warning that the RPC does not answer, and stopped 0.8 s after the node
    of the other chain started, before it read the node's mempool. On
    testnet4, the files of the other chain start with other magic bytes:
    each start reads those of the first block file before it builds or
    opens the index, and names the networks whose magic bytes start it
    (`otherNetworks` of `Haskoin.Indexer.Node.BlocksFolder`). Without
    this check, a start on an index that exists, which runs no survey,
    reads the files with the magic bytes of its network, finds none of
    its blocks, and says that the node was reindexed.
25. An index of one network opened with another. The default folder of
    the index is one for each network (`~/.haskoin-indexer/NAME`), so
    only `--dir` names the index of another network. The files of another
    node, or of another network, do not hold the last settled block of
    the index at its place: the open refuses them (edge case 12), with a
    reason that asks for the folder of this node's index, or a new
    folder, and never to delete this one. Checked with the release
    program: an index of the regtest of each chain given to a node of
    the other, and an index of `btcreg` given to `--net btctest4` on
    files of testnet4. Each start stopped at once, and every file of the
    index kept its bytes. The files of one node read as another network
    of the same folder are refused by their magic bytes (edge case 24),
    except on the two regtests, which share them and their first block:
    only the name of the node tells these apart.
26. A `bitcoind` of the other chain, for the node that the indexer runs.
    Both programs are `bitcoind`, and a machine may have both. The
    indexer asks each one `--version`, in a temporary data folder, and
    never runs the program of the other chain: `--bitcoind` of it ends
    the indexer with a line that names the program and the chain, and one
    of the `PATH` is passed over with a line, and the indexer looks for
    or downloads the program of the network ("The node that the indexer
    runs"). Checked with the release program on the regtest of each
    chain, with each program as `--bitcoind` and on the `PATH`. A
    program that answers nothing that names one of the two runs, with a
    line that quotes its answer.
27. The indexer in a container, or in a service with a filter of system
    calls. The filter may refuse the calls of Landlock with an error, or
    end the process that makes them. The probe asks in a child whose
    signals are blocked, so a kill ends the child only: the node then
    starts unconfined, with a warning that gives the reason ("The node
    that the indexer runs", "The confinement"). A filter that allows the
    question and refuses a later call stops the start of the node, with
    the call and `--node`. Checked in `cbits/check/spawn_check.c`, with
    a helper under a filter of its own that refuses the question with
    `ENOSYS`, with `EPERM`, and kills the process that asks.
28. A node of the user's, given to wallet mode with `--node`, that
    Bitcoin Core loaded from a snapshot of the unspent outputs
    (`loadtxoutset`), and that still validates the chain below the
    snapshot in the background. It is at the tip, but it does not hold
    the blocks below the snapshot, gives as its `pruneheight` the height
    above the snapshot although it deleted nothing, deletes nothing
    below the snapshot on `pruneblockchain`, and sends no ZeroMQ
    notification of the blocks of the background. Every start of wallet
    mode with `--node` asks `getchainstates`, and refuses a node with
    more than one chainstate or one that is not validated, until the
    validation ends (`validationOf` of `Wallet.Node.Kind`). Bitcoin Cash
    Node has no snapshot and no such call: its answer "Method not
    found" is a chain validated from its first block. The node that the
    indexer runs never loads a snapshot, and is not asked. Checked on the
    answers of Bitcoin Core 32.1 on testnet4 during and after the
    validation in the background, and on the answer of Bitcoin Cash
    Node 29.2.0.

## Wallet mode

Wallet mode is the second mode of the indexer, for a user who wants the
answers for the accounts of a wallet, and not the room of the whole
index. It follows only those accounts, keeps the whole history of each,
and lets its node delete each block once it has read it. The whole index
stays the mode of a start that asks for nothing, as before.

The two modes never share a folder. A wallet index has no manifest, and
a start that took its folder for an empty one would build a whole index
in it. So a folder of wallet mode holds a mode file, `wallet`, and a
start reads it right after it has locked the folder, before it chooses a
node: the node of the whole index keeps every block, and a node of
wallet mode deletes them (`Haskoin.Indexer.Wallet.Mode.Start`). The
first build looks for the file too, before it reads or writes anything,
for the callers other than the program. The program asks for wallet
mode with `--wallet` at the first start of an index ("The program in
wallet mode").

The first start of wallet mode asks before its first sync, as the first
start of the node of the indexer asks before it runs one: it lists the
accounts, by their type and their origin, says that an account with
transactions added later costs a new read of the whole chain, and, on a
node of the user's with `prune=1`, that the indexer deletes the blocks
that the node keeps (`Haskoin.Indexer.Wallet.Mode.Question`). A new
first sync links the seen set of the index into its new folder, rather
than copy it, so the first start also tests that the filesystem of the folder
makes hard links, and is refused when it does not.

### Descriptors

The code is in `Haskoin.Indexer.Wallet`, and it is pure apart from the
reading of the input (`readSource` of `Wallet.Input`).

**What the user gives.** The accounts are output descriptors of BIP 380
and BIP 389, one a line: `pkh(KEY)`, `wpkh(KEY)` and `sh(wpkh(KEY))`,
where KEY is an extended public key with an optional origin
`[fingerprint/path]`, then `/<0;1>/*`, or two lines with `/0/*` and `/1/*`.
A checksum after `#` is checked when it is there. A key of SLIP-132 may
stand alone, because its version bytes say the type: `zpub` and `vpub`
mean `wpkh`, `ypub` and `upub` mean `sh(wpkh)`. The file of
`hw exportwallet` (BIP 329 in JSON lines) gives the same descriptors.
Only its `xpub` records of the network of the index are taken, and each
becomes a descriptor from its fields `origin` and `ref`. The input is a
file that only its owner can read or change, or standard input, never
the command line: the keys give every address of the wallet, and a
command line is shown to every user of the machine.

**What it refuses.** A wrong descriptor must give a refusal, never wrong
answers, so the reader takes only the forms above, and refuses each
other form with its own message:

- an `xpub` or a `tpub` alone, which says no type of address: the message
  shows the three descriptors to write;
- `tr`, multisig and every other script, which this version does not
  follow, and segwit on Bitcoin Cash;
- a hardened step after the key, which needs a private key, and every
  private key;
- a key of mainnet on a test network, or the reverse;
- an account of which the input gives one chain only. A wallet uses both
  chains, and a chain added later, once its past is in blocks that the
  index has read, would cost a new first sync.

No message names a key or an address: a message names the type, the
origin, a network or a line.

**The same account in another form.** Two descriptors are the same
account when they have the same type, and their keys have the same
public key and chain code. Those are exactly what derives the addresses,
so two descriptors with the same identity watch the same addresses. The
rest of the text of a key changes no address: its version bytes, its
depth, its parent and its index. The origin is a note that nothing
checks. So a `zpub` and the `wpkh(xpub...)` of its key are one account,
and so is the same key under another origin. The same key with another
type pays other scripts: `pkh` and `wpkh` of one key share no address,
and are two accounts.

**Derivation.** The script of index `i` of a chain is that of the
address that haskoin-core gives the key `i` of the chain
(`tryDerivePubPath`, then `xPubAddr`, `xPubWitnessAddr` or
`xPubCompatWitnessAddr`). Its address key is `addressKey` of the whole
index: one function names an address everywhere. The key of each chain
is derived once, when the descriptor is read.

Measured on 2026-12-07 with the release build, on 24 cores with both
mainnet nodes running (load 1.2 to 2.0), in the order A B B A with a time
slice of 1 ms:

| What | Wall time | Per address |
|---|---|---|
| 100,001 address keys of one chain, 1 core | 2.04 and 2.03 s | 20.3 µs |
| The child keys alone, 1 core | 1.90 and 1.89 s | 18.9 µs |
| The scripts, without their address keys, 1 core | 1.98 and 1.98 s | 19.8 µs |
| 4 chains of 100,001, one after the other, 1 core | 8.14 and 8.10 s | 20.3 µs |
| 4 chains of 100,001, one thread each, 4 cores | 2.67 to 2.70 s | 6.7 µs |

The derivation of the elliptic curve point is 93% of the cost: the
address and its key add 1.4 µs. Each address allocates 63 KB that
lives a moment (34 KB of them in the derivation of the child key), so the
collector takes 1.3% of the time and the largest heap stays below 1 MB.
The functions are pure, so the chains of a wallet, or parts of one
chain, derive on several cores with the same code: 4 chains take 2.7 s
on 4 cores instead of 8.1 s on one. A cheaper derivation would need a
second one beside haskoin-core's, which could differ from it.

### The mode file

The file `wallet` of the folder of a wallet index says that the folder
is one, and holds every state of the index that a start must know: its
network, the width of its fingerprints, the generation that answers,
whether the node that the indexer runs still needs `-reindex` for a new
first sync, and whether the indexer turned the node's network off. A
start reads them in one place, before it starts a node. The code is
`Haskoin.Indexer.Wallet.Mode.File`, whose header lists each field, its
values and what its absence means. An example, during a new first sync
on the node that the indexer runs, whose network the indexer turned off:

```
haskoin-indexer-wallet 1
network btc
width 64
live wallet-8
reindex started
offline first
end
```

- **Text, as the manifest.** A first line with the name of the format and
  its version, one field on each line, a name and a value with one space
  between them, and a last line `end`. Without the last line, a file cut
  at the end of a line would read as a file with fewer fields, which may
  drop the `-reindex` of a sync or a network that the indexer turned off.
- **Refused, never taken for no file.** A file that this version cannot
  read whole is refused, with its reason: a field that it does not know,
  a value outside the set of its field, a field twice, a line of another
  form, a missing field that is required. Taken for no file, it would let
  a start build a whole index in the folder, or a new wallet index over
  the old one. A version that adds a field gives its absence the meaning
  of the state before it: a newer program reads an older file as it is.
- **Each field is acted on.** A start acts on every field that it reads:
  `offline` by the calls of "Driving the node", `reindex` by "A new first
  sync". The value of `offline` is `first`, the node of the
  index: the indexer runs no other node.
- **One write at a time.** The start and the follower change the file,
  each its own fields. Each change
  takes the fields as the last change left them, under a lock in memory,
  runs again the check that it depends on, changes its own fields, and
  writes the whole file under another name, synced, then renamed
  (`Haskoin.Indexer.Wallet.Mode.Folder`).
- **Not the frame of a marker.** A marker of the first build is binary
  after its first line, and a marker that does not decode counts as no
  marker, which is right for a step that can run again, and wrong here.

### Driving the node

Wallet mode reads each block once, through REST, and needs no block below
what it has folded. So it lets its node delete the blocks, and the
indexer decides which. The code is in `Haskoin.Indexer.Wallet.Node`:
`Kind`, `Prune` and `Ceiling` decide, pure, and `Calls` makes the calls
of the RPC that they decide. The arguments and the start of the node are
those of the node that the indexer runs, in `Haskoin.Indexer.Managed`.
The follower of wallet mode makes the calls ("The follower of wallet
mode"), and the program runs it ("The program in wallet mode").

**The arguments.** The node of wallet mode takes the arguments of the
node of the whole index with three changes (`walletArguments`):

- `-prune=1` for `-prune=0`: the node deletes no block by itself, only
  those that the indexer names with `pruneblockchain`. A prune target
  (`prune=550` or more) deletes the oldest blocks whatever the indexer has
  read.
- `-rest=1`: REST serves the blocks of a pruned folder, which the
  readers of the node's files would have to learn.
- `-dbcache=450`: the cache of Bitcoin Cash Node, and of Bitcoin Core on
  a machine of less than 4 GiB. Wallet mode puts memory and the drive
  before speed.

The budget and the ceiling below are facts of each network
(`walletNode` of `Haskoin.Indexer.Networks`): 2 GB and 8 GB on every
network.

**The node ends with the indexer.** A node with `prune=1` deletes nothing
by itself. Left running by an indexer that was killed, it would download
blocks that no one reads, and fill the drive. So its start sets the
death signal of Linux (`PR_SET_PDEATHSIG`) to SIGTERM in the child, on
which the node stops cleanly, as on its command `stop`. The signal comes
when the thread that forked ends, not the process. So the start runs in
a bound thread (`forkOS`) that then waits for the child, and ends only
after it. The child compares its parent with the indexer after it sets
the signal, and ends if the indexer died before. A prune target as the
bound was rejected: it deletes the blocks that the indexer has not read.
Tried on regtest, with the indexer killed by `kill -9`: the node of
Bitcoin Core 32.1 ended 0.16 s later and that of Bitcoin Cash Node
29.2.0 0.15 s later, each after its line "Shutdown done", and each
started again at the same height, with no repair.

**A node left from before.** A wallet index notes its node in
`indexer-node` with two more lines, `mode wallet` and the id of the
index (`renderOwnedNodeFile`). Its start never takes a node over: a node
that still runs from an earlier start of the same index is stopped with
SIGTERM, then started again with the death signal. In a folder whose
node file is another index's, of the whole index or of another wallet
index, or that holds block files and no node file, the start touches no
node, and returns that fact (`checkNodeFolder`) for its caller to ask
or refuse. The whole index reads only its own form of the file, as
before.

**The id of the index.** The first start takes 16 random bytes of the
system, and the index keeps them as 32 hex digits in its file
`index-id`, written with the mode file (`Managed.IndexId`). The id
survives what the device and the inode of the folder, its first name in
the node file, did not: a copy of the folder (`cp -a`, `rsync`, a backup
restored, a move to another drive) has another inode, and the system
numbers some devices at each start, in the order in which it finds them
(the partitions of NVMe drives, the volumes of LVM and of encrypted
drives, btrfs, tmpfs, FUSE). Tried on regtest, a copy of the folder of
an index and its node, started with no terminal and no option of wallet
mode, stopped at the question of a node of another index before, and
follows its node now. The id tells another index apart as the inode
did, and the place of the folder does not count: a node folder given
with `--node-data` outside the index is the index's when its node file
names the id. Two copies of one index are one index: the lock of the
node folder refuses the second while the first runs, and a copy that
starts after the other has deleted blocks that it has not read stops,
as a backup restored too late does ("The follower of wallet mode"). An
index made before the file takes, at its next start, the name of its
folder that its node file gives, and keeps it in `index-id`. The whole
index names no index in its node file, and needs none: it never deletes
a block, and takes again only a node that runs on the folder. Tried on
regtest, a copy of its folder, started with no terminal, starts its
node there and serves.

**Pruning.** Once the node's `size_on_disk` passes the budget, the
indexer asks `pruneblockchain` to the lowest of three heights
(`pruneTarget` of `Prune`): the last block that its folds have made
durable, the node's height, which both programs refuse to pass, and the
height that a new first sync holds. A call that deletes a file makes the
node write its cache of coins, so the indexer does not prune at each
fold. The node keeps the blocks of the tip layer, above the folded
height: 100 to 243 blocks, and up to 531 while the index is more than
4,032 blocks behind the node's best block ("The tip layer"). The ceiling
below does not count them, since the index has read them, nor does the
room of the node before a first sync (`walletNode` of
`Haskoin.Indexer.Networks`), which counts the node's own floor, its 288
newest blocks and its 1,024 of download: the larger layer comes only on
a node more than 4,032 blocks ahead, which that room does not count
either. While the node is behind the index (after `-reindex`, or with an
older copy of its folder), the index folds nothing, and the target is
`J - 1`, below the node's lowest block at the last prune, `J`: the
journal may need block `J` to undo the fold of it, and without a prune
during the wait the node keeps every block that it downloads again. The
node deletes whole files only, and keeps its 288 newest blocks: on
regtest of Bitcoin Core, a call to height 1300, the node's height, kept
the blocks from 1005.

The indexer reads the node's lowest height back after each call, since
Bitcoin Core answers with it and Bitcoin Cash Node with the height
asked, and refuses a node that holds less than it was asked to keep
(`checkPruned`). The answers "Blockchain is too short for pruning." and
"Blockchain is shorter than the attempted prune height." mean "not yet",
not an error (`notYet`): both programs gave them on regtest.

**The ceiling.** Past 8 GB of blocks that the node holds and the indexer
has not read, the indexer turns the node's network off
(`setnetworkactive`), and on again once it has read every block that
the node has connected (`linkStep` of `Ceiling`). Counted on the unread
bytes, not on the node's size: full blocks of Bitcoin Cash put the
node's own 288 blocks above 8 GB. The indexer writes `offline first` in
the mode file before it turns the network off, and clears it after it
turns it on again, so that a start after a crash turns the network of a
node of the user's on again (`turnOnIfOff` of `Calls`). A start turns on
only a network that the indexer turned off, on a node of its network
that prunes by hand, which it asks at that moment (`onAgain` of
`Ceiling`). On a node that keeps its blocks, or prunes them by itself,
it clears the flag and calls nothing: the indexer turns off only a node
with `prune=1`, a node reads that setting only when it starts, and a
node starts with its network on, so such a node has restarted since,
and its network is on unless its owner turned it off. The bytes read
are the sizes of the blocks that the follower has read, through a
function that `linkFacts` takes (`Wallet.Follow.Chain`).

**The node's network.** The whole index refuses the files of another
network by their magic bytes and their first block. Wallet mode reads
its node through RPC and REST only, and `--node-rpc` reaches any node: a
wrong port, or a user and a password that two nodes share. A node of
another network answers every call; its blocks link from a block 0 whose
previous hash is zeros; and a payment to a key of the wallet reads as a
payment to an address of `--net`. The index would answer for another
chain, and on a node with `prune=1` the indexer would delete that node's
blocks and turn its network off. So each start of wallet mode, with
either node, asks `getblockhash 0` and `getblockchaininfo` right after
the check of the program and its version, and refuses a node whose block
0 is not the first block of `--net` (from haskoin-core) or whose `chain`
is not the name of `--net` (`chainName` of `Haskoin.Indexer.Networks`:
`main`, `testnet4`, `test4`, `regtest`), with the code 1 (`chainRefusal`
of `Wallet.Node.Network`). With a node of the user's, that is before any
other question to the node, the question to the user, and the files that
the first start writes (`settle`: the accounts, the id of the index and
the mode file). The node that the indexer runs starts after them, since
its folder notes the id of the index, and with the `-chain` of `--net`:
the check runs once it answers. This check asks a node that answers; it
is not the refusal of a data folder that holds only the blocks of
another network (`otherNetworkBlocks`, above), which reads the files of
a folder before a node runs in it. The block 0 does not tell every
network apart: the chipnet of Bitcoin Cash Node starts from the block 0
of its testnet4, and names itself `chip`. Bitcoin and Bitcoin Cash share
the block 0 of mainnet and the name of regtest: the check of the program
tells them apart.

The follower checks again, since a node may be replaced under a
running program: at its start and after each restart of the node that
it notices (below); before each call that changes the node, in the
request that decides it (`pruneDue`, the ceiling, `turnOnIfOff`); and
on the block that it reads at height 0, which must be the first block
of `--net`. Each refusal ends the follower with its sentence.

**A node of the user's.** The indexer never starts, stops or configures
it: its own setting decides (`kindOf` of `Kind`), from
`getblockchaininfo` and whether its REST answers. A node that keeps its
blocks is never pruned, and has no budget, no ceiling and no flag. A
node with `prune=1` is pruned as the node of the indexer. The first
start asks first, with a warning; a node set to `prune=1` between two
starts is pruned from the next start with no question, since that
setting exists only so that a program prunes the node: setting it is
the consent. Each start that finds a node of the user's with
`prune=1` says so in one line of the log; the node that the indexer
runs is pruned with no word. A node that prunes by itself is refused,
as are a node with no REST and a node that has deleted a block that the
index has not folded. On regtest of both programs, a node with
`-prune=550` was refused with its line, and a node that keeps its
blocks was not pruned: the rule gave no height, and a call made anyway
was refused by the node. A node loaded from a snapshot is refused until it has
validated the chain below the snapshot: edge case 28.

**One wallet index on a node of the user's that prunes on request.**
Each index prunes the node behind its own folds. A second index on the
node finds deleted blocks that it has not read, and needs a new first
sync, which the node serves only once it has downloaded the chain again.
The locks of the indexer do not cover this: they hold the folder of an
index, and the node that the indexer runs, whose node file names its
index. So the follower claims such a node (`Wallet.Node.Claim`): the
file `indexer-wallet` of the node's data folder names the id of the
index, in the line `index ID` of the node file of a wallet index. The
claim is made at each start and after each restart of the node, before
any call that changes the node, and again before each
`pruneblockchain`: `pruneTo` takes the right to prune, which only the
claim gives for a node of the user's.

- Two starts at the same moment: each writes the file whole under a name
  of its own, then links it to `indexer-wallet`, which fails when the
  file is there. One link wins, and both read back the same file.
- The first start refuses a claimed node before its question, by a read
  that writes nothing; so does a later start before the question of an
  added account or of a new first sync, whose yes writes the accounts
  or the next generation before the follower claims the node. On a
  node that the other index has pruned, the claim is said, not the
  blocks that the node lacks (`othersClaim`): a `-reindex` would not let
  this index use the node. So the follower reads the file before it
  waits for a node of the user's that lacks the first blocks of a new
  first sync, and refuses such a node instead.
- Only the user releases a claim, by deleting the file: an index cannot
  tell that another is gone for good. A file deleted under a running
  index is claimed again at its next prune.
- A copy of the folder of an index has its id, and the file cannot tell
  the two apart: two copies started on one node would each prune it
  behind their own folds. So the running index holds a lock (`flock`,
  as for a folder: "One indexer on a folder") on the node's data folder
  itself, from just before its first claim to its end. A copy that
  starts meanwhile is refused when it claims the node, before it writes
  the file and before any call that changes the node; of two copies that
  start at the same moment, one takes the lock. The folder and not the
  file, since the user may delete the file under the running index: a
  copy would then write it again, lock the new file, and run beside the
  index. Another index is refused there too, and writes no claim that
  would stop the running index at its next prune. The system releases
  the lock however the process ends, so a crash leaves none behind. The
  check before the question does not look at the lock: the yes of a
  copy writes only in the copy's own folder.
- A node that keeps its blocks serves any number of indexes: nothing is
  written in its folder. The node that the indexer runs is not claimed:
  its node file names its index already.
- A node that the indexer cannot claim is never pruned, and the start is
  refused: an RPC that is not on the loopback, a folder in which the
  indexer cannot write, or a folder that is not the node's. The node's
  log path tells the last (`logpath` of `getrpcinfo`, in the folder of
  the network's files on Bitcoin Core 32.1 and Bitcoin Cash Node 29.2.0),
  so a node with `-debuglogfile` elsewhere is refused too.

Rejected: a lock (`flock`) in place of the claim, which holds only
while an index runs, when the deleted blocks are lost for good, also to
an index that is stopped: the lock above only adds the case of a copy,
and of an index started while the file is deleted; a lock on the file of
the claim, which the user may delete under the running index, when a
copy writes it again and locks the new file; and the node file
`indexer-node`, whose pid and ports the indexer reads as those of its
own node.

### Reading through REST

Wallet mode reads the blocks, and the outputs that they spend, through
the REST interface of its node only, also from a node that keeps its
blocks: one way to build a wallet index, whatever the node. It reads no
file of the node, whose formats are not public and which a pruned node
deletes. The whole index keeps reading the files ("The first build").
Once the bytes are in memory, both modes read them with the same code:
the scanner of the first build gives the ids and the places, and
`outputKey` of `Kernel.ScanRecords` gives the address key of each script.

The code is in four modules, which the follower of wallet mode and its
routes call: `Node.Rest.Client` (HTTP), `Node.Rest` (the calls and the
formats of their answers), `Wallet.Rest.Block` (a block and its spent
outputs, checked) and `Wallet.Rest.Range` (the blocks from a height on,
in order).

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

**The client.** HTTP/1.1 GET on a connection that stays open from one
request to the next: three requests a block, a million blocks, would
otherwise be three million connections. The nodes close a connection
idle for 30 s (`-rpcservertimeout`): a request whose connection ended
before any byte of its answer is sent again once, on a new connection.
The body goes into one buffer of the size of its `Content-Length`,
straight from the socket, so a block is never copied; a body above what
the request takes is refused before any memory is taken for it. A block
may have 256 MiB, eight times the 32 MB of Bitcoin Cash today. Its spent
outputs are asked once the block is checked, and may have 10,300 bytes
for each of its inputs (`largestSpent`): a spent script has 10,000 bytes
at most, and one bound for all blocks would be too low for a block of
Bitcoin Cash of 32 MB, whose inputs can spend 7.8 GB. Every wait has a
bound (60 s). The
failures are kinds that a caller can act on: not found, busy, another
status, unreachable, closed, cut short, too large, timed out, unreadable.
No library: `http-client`, which the RPC uses, gives a body in pieces to
join, and keeps its connections open until the collector finds them,
while Bitcoin Cash Node waits for every open connection before it stops:
the indexer must close them first (`closeConnection`).

**A range.** `readRange` reads the blocks from a height with one thread
for each connection, each taking the next height, and gives them to an
action in the order of the heights. The action runs in a thread of its
own while the caller waits, and the reading ends and joins it, with the
readers, on every way out. A thread takes a height only within
a window as wide as the count of connections above the block that the
action takes next: with K connections, at most K blocks wait in memory
besides the one that the action has, whatever the speed of the action.
The threads also check the blocks, on as many cores, and apply a
function of the caller to each block, whose result they evaluate whole
before the action gets it beside the block. The follower of wallet mode
makes there what depends on the block alone: the sorted ids of its
transactions and its sorted key sets ("The tip layer"), with the sort
kernel of the first build. Its thread of the steps, the limit of a
first sync (below), then only inserts the ids and writes the key sets.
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

**The speed.** Measured on 2026-12-07, the release build on 24 cores,
the node on the same machine, each run alone on a quiet machine (a
load of one minute of 0.4 to 2.9). Each connection works on one block
at a time: the hash of the height, the block and its checks, then its
spent outputs and theirs. The reader held 112 to 377 MB of resident
memory in every run. On mainnet, 500 blocks from each
height, read a second time (the first read, partly from the drive, took
up to 42 % longer):

| 500 blocks from | MB, with spent outputs | 8 connections | 4 | 1 |
|---|---|---|---|---|
| Bitcoin 500,000 | 609 | 1,237 MB/s | 739 | 208 |
| Bitcoin 781,893, the heaviest 500 | 1,266 | 2,062 MB/s | 1,304 | 412 |
| Bitcoin 977,500 | 948 | 1,312 MB/s | 754 | 198 |
| Bitcoin Cash 500,000 | 46 | 402 MB/s | 291 | 82 |
| Bitcoin Cash 512,572, the heaviest 500 | 1,665 | 1,109 MB/s | 668 | 235 |
| Bitcoin Cash 977,500 | 69 | 486 MB/s | 345 | 102 |

The whole testnet4 chains, from the page cache: Bitcoin Core, 165,193
blocks and 13.8 GB, in 25.5 s with 8 connections (6,480 blocks a
second), 42.2 s with 4, 77.1 s with 2, 160.2 s with 1; Bitcoin Cash
Node, 335,516 blocks of 0.9 kB on average, in 10.5 s with 8 connections
(31,887 blocks a second) and 245.4 s with 1. On both mainnets, the 500
blocks from 500,000 and from 977,500 gave the counts of outputs and
inputs that the whole index has for them.

The processor time of the reader follows the outputs and the inputs
more than the bytes: about 350 ns for each output or input (the address
keys, the arrays), 0.56 ns for each byte (the scanner and its SHA-256),
and 80 µs for each block. The node takes 30 to 70 % of that. With one
connection, large blocks keep the reader's thread busy all the time,
and small ones leave it waiting for the node: 730 µs a block on the
testnet4 of Bitcoin Cash Node, for three requests and 200 µs of
checks. With 8 connections the reader takes 2 to 5 cores and the node 1
to 1.7: no side fills the processors, each connection waits for the
node, then checks, in turn. More connections would read faster, up to
the 16 requests that both nodes serve at once by default
(`-rpcthreads`).

A whole first sync, the reading alone: Bitcoin has 787 GB of blocks,
about 118 GB of spent outputs (33 bytes an input), 4.04 billion outputs
and 3.58 billion inputs, so about 3,200 s of the reader's processor: 12
to 16 minutes with 8 connections, 1.2 to 1.4 hours with one. Bitcoin
Cash has 218 GB of blocks, about 35 GB of spent outputs, 1.16 billion
outputs and 1.03 billion inputs, about 1,000 s of the processor: 5 to 7
minutes with 8 connections, 25 to 30 with one. What wallet mode does
with each block comes on top: the sorts of its ids and key sets in the
readers, the rest in the thread of the action.

That thread was the limit of a first sync. On Bitcoin mainnet, a whole
first sync of 7608faf, which read with 4 connections and did all the
work of a block in that thread, took 4,513 s: 199 MB of the node's files
a second. The program took 1.26 cores on average and the node almost
none; the readers alone would read the chain in 12 to 16 minutes. Three
changes then took work out of that thread: the readers sort the ids and
the key sets of each block, a fold takes 432 blocks while the index is
far behind the node, and a worker writes the merges of the seen set
beside it. With them and 6 connections, the same sync took 2,511 s:
358 MB of the node's files a second, with 2.02 cores on average
("Checked on mainnet"). What that thread still does for each block is
mostly the match of the block's keys against the window: about 1.5 ms
of the 3.4 ms of a block on blocks 856,000 to 897,000.

The program reads with 6 connections. Since the sorts of each block
moved into the readers, they are the limit between two folds: on blocks
856,000 to 897,000 the thread of the action waited for a block 28 % of the
time with 4 connections and 10 % with 6, and a block took 4.2 to 4.3 ms
with 4 and 3.9 ms with 6 (4 cores, release build). Two more blocks then
wait in memory, and the peak of the memory that the program wrote rose from
389 MB to 445 MB in that stretch. With 8 connections the processor, with
the 4 cores that `--cores` gives by default, is the limit first. 6 is well
below the 16 requests that a node serves at once, and the follower makes
its RPC calls one at a time, so they find a free thread.

### The seen set

**The problem.** In wallet mode the index keeps the history of the
addresses that it watches, and no other. When it starts to watch a new
address, it must know whether a block that it already folded paid that
address: if one did, the history of the address lies in blocks that the
index no longer reads, and it must search the chain for it before it
answers. The seen set answers that question. It holds a fingerprint of the
address key of every output of every folded block. It never says "not
seen" for a key that a folded block paid: that would be a wrong answer. It
may say "seen" for a key that no block paid, a false alarm: the wallet
index then takes the key for one whose history it lacks, and its answers
refuse that address ("The wallet index").

**The fingerprints.** A fingerprint is the first 6 to 12 bytes of an
address key, 48 to 96 bits, most significant byte first. The width is
chosen when the set is made, in whole bytes, 64 bits by default, and the
set keeps it for its life, written in its manifest: fingerprints of
another width are other numbers, and a wider set needs the bytes that
the fingerprints dropped. With n distinct fingerprints of w bits, a key
that no block paid is seen with a chance of n / 2^w. On Bitcoin, n is 1.57 billion: the
chance is 5.6 × 10⁻⁶ at 48 bits, 2.2 × 10⁻⁸ at 56 bits, 8.5 × 10⁻¹¹ at 64
bits, and 0 at 96 bits, where a fingerprint is the whole key.

**A run.** The set is runs of fingerprints. A run is sorted, holds each
fingerprint once, and is coded as the gaps between its fingerprints with a
Golomb-Rice code, in blocks of 4,096 bytes. Coded this way a fingerprint
takes about log2(2^w / n) + 1.5 bits: 35.0 bits at 64 bits on Bitcoin,
where a plain array takes 64 and a Bloom filter of the same chance of a
false alarm takes 1.44 × 33.5 = 48.2.

A block, in bytes:

| Bytes | Field |
|---|---|
| 0 and 1 | the count c of its fingerprints, most significant byte first, 1 to 32,745 |
| 2 | the Rice parameter k of the block, below the width in bits |
| 3 to 4,095 | the codes of the c − 1 gaps after the first fingerprint, bit by bit, the most significant bit of each byte first, then bits of 0 to the end |

The first fingerprint of a block is not in the block. The gap of a
fingerprint f(i) is d = f(i) − f(i−1) − 1, as the fingerprints of a block
all differ. Its code is d >> k bits of 0, a bit of 1, then the k low bits
of d, the most significant first. A block holds 32,745 fingerprints at
most: the first, and a code of one bit for each of the 32,744 bits after
the header, gaps of 0 with k = 0.

A file of a run is its blocks, then the first fingerprint of each block,
w bytes each: blocks × (4,096 + w) bytes. The reader holds the table of
first fingerprints in memory. A search by halves in it gives the one block
that can hold a fingerprint, at the place 4,096 × its number: no offset is
needed, as all blocks have one size.

**The parameter.** For gaps that fall as those of random points, the best
Rice parameter for a mean gap m is the largest k with 2^k ≤ 2 ln(φ) m =
0.9624 m (φ is the golden ratio). The simpler rule k = floor(log2 m) gives
the same k, but for a mean from 2^j to 1.039 × 2^j, where it gives j for
j − 1 and costs up to 0.04 bits a fingerprint. Each block has its own
parameter, which the coder takes from the mean gap of the block before it, and the
first block of a file from the size of its range over a count that the
caller gives. So a merge, which does not know how many fingerprints it
writes before their duplicates go, writes each block with the best
parameter for that block, and a block keeps its own parameter where the
fingerprints are denser or sparser than elsewhere. A parameter one step
off costs 0.33 to 0.42 bits a fingerprint, which a parameter of the whole
run, from a count that a merge must guess, would risk.

The coder is in C (`cbits/haskoin_indexer_seen.c`), on numbers of 128
bits, so that one code serves every width: from 72 bits on, the remainder
of a gap passes 64 bits. A coder in Haskell would need two words with
carries between them, a second path that a test must catch at each width,
and it was slower where Haskell has its easiest case: at 56 bits, a
decoder in Haskell took 16.0 ns a fingerprint and wrote nothing, the C
13.1 ns with each fingerprint written (2026-12-07, one core).

**The tree of runs.** The set is a log-structured merge tree:

- Each fold writes runs of tier 0, of the fingerprints of the outputs of
  its blocks: one for each 2^20 keys that they pay, most often one, so
  that the memory of a fold does not grow with the size of its blocks.
  The largest fold of 144 blocks of Bitcoin pays 1.7 million keys, and
  of Bitcoin Cash 3.7 million; a fold of 432 blocks, far behind the node
  ("The tip layer"), up to three times as many. The runs of a fold are
  committed together. A fold of a block that later leaves the chain is
  never taken out: its keys stay "seen", which can refuse an address for
  nothing, where a key taken out that another block paid would be a
  wrong answer.
- Four runs of one tier merge into one of the next tier.
- The base is one large run, cut in parts by the first bits of the
  fingerprint, each a file of 64 MiB at most. When the fresh runs, those
  of the tiers, pass half of the base, they merge with it into a new
  base: a flush.
- A merge whose output is larger than a part is written one part at a
  time, a step, each committed alone. A file of an input is deleted as
  soon as the parts written cover its range. So the memory of a step, its
  time and the room that the drive needs beside the set are those of one
  part, whatever the size of the set: the drive holds at most the base,
  the fresh runs and one part. The fresh runs hold mostly keys that the
  base does not, so the peak is little above the set.
- At most one merge of several steps runs at a time. A merge into one
  file, such as that of four small runs of tier 0, is done in one step,
  and goes first: it can come between two steps of the merge that runs,
  and it leaves that merge as it is, at the same part and with the same
  inputs. Folds come between two steps of a merge of several steps in
  normal work: the follower of wallet mode writes the steps beside its
  other steps, one at a time, and folds between two ("The follower of
  wallet mode", "The merges of the seen set"). The merge still ends
  after its own steps, whatever folds and merges of one step come
  between them.
- One change of the set at a time: a fold or a step of a merge is
  planned on the committed state, and committed before the next one is
  planned. A step and the first run of a fold take the name of their
  file from the same number of the state, so two changes planned on one
  state would take one name. Only the write of the file of a step may
  run in another thread; its commit checks that the store is still at
  the commit that the step was planned on, and that the file is on the
  drive with the size that the step says, else it is a defect and
  commits nothing.

A check reads, in each file whose part holds the fingerprint, the one
block that the table names: no read when the fingerprint is the first of
a block or lies below the first of the file. A key that is not seen costs
one read for each run. A check of many keys at once, such as the 100,001
addresses of a new account, reads each block once for all the keys that
fall in it.

**Crash.** A change of the set writes new files under new names, and has
the system put them on the drive. The caller then commits the new state in
its manifest, by one rename, and only then are the files that the new
state no longer names deleted. A crash before the commit leaves files that
no manifest names; a crash after it leaves files that the new state
dropped. The start deletes both: every file of the folder with the name of
a file of the set that the manifest does not name. So does a stop while
another thread writes the file of a step: the file has a name that no
state names, and nothing but the start deletes it, since the next
change may take the name. A file is never written
twice, so a reader that holds a file open reads it whole while merges go
on: a snapshot of the set is its files, open.

**A new first sync.** A new first sync links the files of the set of the
generation before into its own folder: it starts with every key of that
set, and no copy. The link raises a number of the names (the lineage),
so the new files of the new generation never take the name of a file
that both folders hold. The start deletes the folder before once the new
generation is live, and the new writer then merges the linked runs as
any other.

**The manifest** of the set is text, one fact a line. This one holds a
base in two halves, run 1, a fresh run of tier 0, run 2,
and a flush of both into run 3, which has written its first half:

```
haskoin-indexer-seen 1
width 64
lineage 0
next-run 4
next-file 5
run 1 base
file seen-0-1 1 0 100 2
file seen-0-2 1 1 90 2
run 2 fresh 0
file seen-0-3 0 0 10 1
run 3 base
file seen-0-4 1 0 105 2
merge 3 1 1 1 2
end
```

A `run` line gives the number of a run and its tier; its `file` lines give
each file in the order of the ranges: the name, the part as its count of
first bits and their value, the count of fingerprints and the count of
blocks. A `merge` line names a merge of several steps that has not ended:
the run that it writes, the bits of its parts, the part that it writes
next, and the runs that it reads. The numbers of the next run and the next
file make each name new, and the lineage is the first number of a name.

#### Measured

`bench/SeenSet.hs` built the set of each whole chain at 56 bits on
2026-12-07, built for release, from the index of the first build and the
node's files: Bitcoin to height 978,084 (6,793 folds, 3.74 billion keys
of outputs, 1,566,177,066 distinct fingerprints) and Bitcoin Cash to
980,550 (1.07 billion keys, 368,626,338 distinct fingerprints). One read
of the blocks fed several builders at once, which differ by the share of
the base at which the fresh runs flush, each in a scope of 512 MB with 4
threads. Builds of other work kept the load average at 2 to 5: a time
below is the work of one builder, on one core, and not the time of the
read, as each builder waits for the slowest. Sizes and memory do not
depend on the load. Below the height where Bitcoin Cash left Bitcoin,
both chains gave the same bytes at each step. These builds wrote one run
for each fold, before a fold of more than 2^20 keys wrote several: 902
folds of Bitcoin and 28 of Bitcoin Cash have more.

| Measure | Bitcoin, 1/8 | Bitcoin, 1/2 | Bitcoin Cash, 1/8 | Bitcoin Cash, 1/2 |
|---|---|---|---|---|
| Bytes of the set at the end | 5.37 GB | 5.48 GB | 1.35 GB | 1.37 GB |
| Largest bytes of its folder | 5.45 GB | 5.49 GB | 1.43 GB | 1.45 GB |
| Runs at the end | 8 | 14 | 10 | 5 |
| Bytes written | 93.8 GB | 58.2 GB | 21.0 GB | 13.8 GB |
| by the runs of the folds | 11.7 GB | 11.7 GB | 2.9 GB | 2.9 GB |
| by the merges of the tiers | 23.3 GB | 30.1 GB | 5.6 GB | 6.9 GB |
| by the flushes into the base | 58.7 GB, 37 | 16.3 GB, 13 | 12.5 GB, 21 | 4.0 GB, 9 |
| Work of the folds and the merges | 1,955 s | 1,451 s | 640 s | 539 s |
| Slowest step of a merge | 1.4 s | 1.4 s | 1.1 s | 1.1 s |
| Slowest fold with the steps after it | 84 s | 87 s | 20 s | 22 s |
| Largest live data of the heap | 40 MB | 37 MB | 49 MB | 49 MB |
| Largest resident memory | 279 MB | 256 MB | 173 MB | 168 MB |
| Tables of first fingerprints | 9.2 MB | 9.3 MB | 2.3 MB | 2.3 MB |

At a share of 1/4, Bitcoin wrote 70.0 GB, peaked at 5.59 GB and took
1,620 s. The estimates were 5.27 GB for Bitcoin and 1.34 GB for Bitcoin
Cash. The set is larger than one run of each fingerprint by the
fingerprints that two runs hold: after a flush of every run, the set of
Bitcoin was 5.28 GB in one run, 26.99 bits a fingerprint, where the
formula above gives 26.95. At a share of 1/2 the set held 0.6% fewer to
4% more bytes than at 1/8 over the chain, as the flushes of the two
came at other heights, and 2% more at the end. The tables of first
fingerprints take the width for each block of 4 kB: at 96 bits, 39 MB
for Bitcoin.

**Checks.** On the sets of Bitcoin, 200 keys one at a time and a batch
of 100,001 random keys, in the order A B B A (load 1.2 to 3.4); cold is
with the pages of the set dropped from the cache of the system before
each check:

| Runs that a check reads | 1 | 8 | 14 |
|---|---|---|---|
| A key that no block paid, cold | 0.13 ms | 0.77 to 1.04 ms | 0.96 to 0.98 ms |
| A key that a block paid, cold | 0.08 ms | 0.21 to 0.28 ms | 0.17 to 0.25 ms |
| A batch of 100,001 keys, cold | 1.37 s | 2.36 to 2.91 s | 3.27 to 3.30 s |
| The same, warm | 0.85 s | 1.25 to 1.28 s | 1.75 to 1.80 s |

The set of 1 run is that of 1/2 after one flush of all its runs, which
wrote 5.31 GB in 86 s and peaked at 5.63 GB. On Bitcoin Cash, in the
same order (load 1.1 to 1.9), 10 runs at 1/8 and 5 at 1/2: a key that
no block paid 0.52 to 0.83 ms and 0.40 to 0.43 ms cold, the batch 1.50
to 1.54 s and 1.64 to 1.67 s cold, 0.84 to 0.89 s and 0.88 to 0.96 s
warm: the batch reads mostly blocks of the base. The whole check found every key of the address file of the index
in the set: 1,566,177,080 keys on Bitcoin (14 pairs share a
fingerprint) and 368,626,339 on Bitcoin Cash. Of 2.0 billion random
fingerprints, 38 were seen on Bitcoin where 43.5 are expected, and 13 on
Bitcoin Cash where 10.2 are.

**Following the chain.** The last 365 folds of each chain, a year, were
given again to a copy of the whole set, as when the indexer follows the
chain. On Bitcoin, 387.5 million keys, 1.06 million a day: at 1/8 the
set wrote 8.14 GB in the year, 22 MB a day, of which 0.85 GB the runs of
the folds, 2.0 GB the merges of the tiers and 5.28 GB one flush; its
slowest step took 0.9 s, and its slowest fold with the steps after it
87 s, the flush. At 1/4 it wrote 3.18 GB, 9 MB a day, with no flush. A
flush comes when the fresh runs reach a share of the base, and writes
the base again: at 1/8 about 9 times the bytes that the fresh runs grow
by, and at 1/2 about 3 times, whatever the size of the set. So at 1/2
the set of Bitcoin flushes every few years, and writes about 14 MB a
day (computed from the year at 1/8, not run). On Bitcoin Cash, 17.8
million keys in the year: 138 MB at 1/8 and 134 MB at 1/2, no flush at
either; over the year a check read 6 to 12 runs at 1/8 and 7 to 15 at
1/2, and a fold with its steps took 0.6 s at most.

**The share of a flush.** The fresh runs flush at half of the base. By
the measures above, the peak on the drive is then 0.6% higher on
Bitcoin and 1.5% on Bitcoin Cash, 34 and 21 MB, and the set 1 to 2%
larger at rest, while a first sync writes 34 to 38% fewer bytes, 36 GB
fewer on Bitcoin, in 16 to 26% less work, with the same memory; a check
reads about as many runs over a year. An eighth was the first choice. A
larger share, or no flush before the end of a first sync, would keep
more copies of keys in the fresh runs: the runs of the folds of Bitcoin
alone are 11.7 GB, twice the set. A first sync at 1/2 that went on at
1/8 would flush once more at its end, for checks of one run, and peak 3%
higher: 5.63 GB on Bitcoin. One share serves both.

**Memory.** The writer holds the tables of first fingerprints, the
width for each block of 4 kB of the set, and one of two things at a
time: a step of a merge, about 1 MB read for each input and 24 bytes for
each fingerprint of the range that it merges, or a run of a fold, about
24 bytes for each of its keys, held then joined, and the width and 3.4
bytes for each fingerprint, sorted then coded. A run of a fold holds
2^20 keys at most: 37 MB at 64 bits, 36 MB at 56. The live data, as the
runtime samples it at its major collections, was 40 MB at most on
Bitcoin and 49 MB on Bitcoin Cash at 56 bits, and the resident memory
168 to 279 MB; at 64 bits, 28 and 16 MB, and 329 and 159 MB at most
(under "The width"). The runtime of Haskell holds 3 to 12 times the
live data, most of it lost to the fragmentation of its large buffers (134 MiB on Bitcoin at
1/8). Before a fold was cut in runs, its memory grew with its blocks:
over the largest blocks of Bitcoin Cash, heights 500,000 to 559,999,
whose largest fold pays 3.7 million keys, the live data fell from 35 to
13 MB and the resident memory from 119 to 90 MB once cut; with 7 folds
joined in a run, from 189 to 14 MB and from 291 to 91 MB.

**The width.** The size of a fingerprint is log2(2^w / n) + 1.5 bits,
which the run of Bitcoin above confirms at 56 bits; with the 1.57
billion fingerprints of Bitcoin it makes a set of 3.7 GB at 48 bits
(computed, not built). A batch of 100,001 keys, the addresses of a new
account, then refuses one of them by accident with a chance of 43% at
48 bits, 0.22% at 56 (1 account in 460) and 0.00085% at 64 (1 in
118,000). 64 bits are the default: a false alarm 256 times rarer, for
31% more bytes at rest, 15 to 19% more bytes written and, where a build
ran alone, 3% more work, measured below. 48 bits would refuse an
address of nearly every other new account.

On 2026-12-08 the sets were built again at 56 and 64 bits, each build
alone on its read of the blocks, with the policy above (a flush at 1/2,
a run of a fold for each 2^20 keys), in a scope of 512 MiB with 4
threads. On Bitcoin Cash the builds kept the other work of the machine
away, in the order 64, 56, 56 and 64 bits, then 72 and 96 bits once,
at a load of 2 to 6 (7 to 9 in the last three minutes at 96 bits): the
two builds of one width wrote the same bytes, and their work differed
by 1.5% at most. On Bitcoin one build of each width ran beside the
builds and tests of other work, at a load of 3 to 20 at 64 bits and 3
to 72 at 56 (10 and 28 on average): their bytes do not depend on the
load, but their times differ by the load as much as by the width.

| Measure | Bitcoin, 56 | Bitcoin, 64 | Bitcoin Cash, 56 | Bitcoin Cash, 64 | Bitcoin Cash, 72 | Bitcoin Cash, 96 |
|---|---|---|---|---|---|---|
| Bytes of the set | 5.48 GB | 7.17 GB | 1.37 GB | 1.78 GB | 2.10 GB | 3.21 GB |
| Bits for each distinct key | 28.0 | 36.6 | 29.7 | 38.7 | 45.6 | 69.7 |
| Largest bytes of its folder | 5.59 GB | 7.33 GB | 1.45 GB | 1.90 GB | 2.24 GB | 3.25 GB |
| Bytes written | 58.7 GB | 69.7 GB | 13.8 GB | 15.8 GB | 20.2 GB | 29.7 GB |
| Work of the folds and the merges | 1,855 s | 1,706 s | 459 and 466 s | 475 and 476 s | 528 s | 687 s |
| Largest resident memory | 217 MB | 329 MB | 132 and 135 MB | 148 and 159 MB | 181 MB | 318 MB |
| Largest live data of the heap | 23 MB | 28 MB | 15 MB | 16 MB | 17 MB | 22 MB |
| Tables of first fingerprints | 9.3 MB | 14.0 MB | 2.3 MB | 3.5 MB | 4.6 MB | 9.4 MB |

The whole check found every key of the address file in each set of 64
bits or more: 1,566,177,080 on Bitcoin and 368,626,339 on Bitcoin Cash,
no two of them with one fingerprint, where 0.066 and 0.0037 pairs are
expected at 64 bits. Of 2.0 billion random fingerprints, none was seen
at 64 bits, where 0.17 and 0.04 are expected. A false alarm of 64 bits
is too rare to count, so a walk of the address files counted the pairs
of keys that share their first w bits instead: they follow
n(n − 1) / 2^(w+1) from 32 to 64 bits on both chains, 1,115,704 against
1,115,455 at 40 bits and 14 against 17.0 at 56 on Bitcoin, 248 against
241 at 48 on Bitcoin Cash. The first bits of the keys are uniform, and
the chance n / 2^w holds at 64 bits too.

**The time of a first sync.** The first build reads and scans the
whole chain of Bitcoin in 289 s on 24 cores and 476 s on 4 (step 2),
and that of Bitcoin Cash in 87 s. The set takes, at 56 bits beside other
builders, 1,451 to 1,955 s of one core for Bitcoin and 539 to 640 s for
Bitcoin Cash, and at 64 bits 1,706 s for Bitcoin beside other work and
476 s for Bitcoin Cash alone: when the node holds the chain, the set is
the slowest part of a first sync of wallet mode, by 3 to 7 times on
Bitcoin and 5 to 7 on Bitcoin Cash. When the node
downloads the chain at the same time, the set keeps up with 500 blocks
or more a second. On Bitcoin, a merge cost about 63 ns for each fingerprint
written, of which the coder alone takes 39 (decode 13, merge 10, encode
16), and a fold about 65 ms, of which coding its 357,000 fingerprints
takes 6. Larger runs of folds lift it most: with a run for 7 folds,
Bitcoin Cash took 313 s at 1/8 and 220 s at 1/2, and wrote 15.7 and 9.1
GB, for 132 MB of live data in place of 49; a run of a fold now holds
2^20 keys at most, and a larger bound buys this with memory. The steps of a flush write parts
that do not overlap, and could run on several cores.

### The wallet index

**The problem.** Wallet mode reads every block of the chain once,
through the REST interface of its node, and keeps the transactions that
concern the accounts of the wallet. Its node deletes each block once it
is read, so what an answer needs must be in the files of the indexer:
the transactions themselves, the outputs that they spend, the address
records. For every watched address the answers must be those of the
whole index, number for number, and the files must survive a stop at
any moment and a reorganisation below what was folded.

**The parts.** The wallet index of one generation
(`Haskoin.Indexer.Wallet.Index`) is three things: the watched window,
the keys that it looks for (`Haskoin.Indexer.Wallet.Window`); the tip
layer, the blocks above the last fold, in memory
(`Haskoin.Indexer.Wallet.Tip`); and the wallet store, the folded blocks,
on the drive (`Haskoin.Indexer.Wallet.Store`). The answers join the
record of an address in the store with the changes of the tip layer,
as a fold would (`Haskoin.Indexer.Wallet.View`). Everything of a
generation is in its folder.

#### The watched window

Each chain of an account (receiving, change) has `u`, its highest used
index that the uses reach from −1 by steps of at most 1,000, the
largest gap of `hw`. The window watches the indexes 0 to `u` + 100,000
of each chain. A use is an output of a wallet transaction to a watched
address, for each chain that derives it. A use farther than 1,000 past
`u` is kept in memory, not counted, until the uses between reach it; a
start finds it again in the address records of the store. `u` never
goes down, also when its block leaves the chain. The window grows by
whole steps of 1,000 keys, so its end is `u` + 100,000 or up to 999
past it.

An address enters the window when its chain reaches it, whatever other
address had its key before, so the `u` of a chain never depends on
which chain watched a key first. A key that no address had is _new_:
its past is in blocks that the index did not read for it (below). A key
that another address with the same script had _joins_: the wallet holds
its past, and its uses so far count for the new address too, as a start
counts them from the address records: the record of the store, the
blocks of the tip layer read again, and the mempool. Two chains have one
address only when two accounts derive one script, which the descriptors
do not give: the same account in another form is followed once ("The
same account in another form"). The window does not rely on it.

The keys of all chains are in one table of 12-byte keys
(`Haskoin.Indexer.Wallet.KeyTable`): the three words of each key by its
rank (12 bytes), and a table of slots of 8 bytes, exactly twice as
many as the keys, each the second word of a key and its rank (open
addressing). A lookup reads the slot that the first and the third words
of the key give, by a multiplication, and the slots after it until an
empty one; it is made on the bytes of the outputs of a block where the
scan wrote them, and makes no value of the heap. Rejected: a map of
keys (80 bytes a key on the heap, and a value made by each lookup),
slots of 16 bytes that hold the whole key, a sorted array (17 reads a
lookup for 100,001 keys), and a power of two of slots, at least twice
the keys, which up to doubles the slots for a mask in place of a
multiplication: on 2026-12-11, A B B A, a window of 3 accounts took
24.0 MB with it and 16.8 MB without, and a miss 17 ns against 21 ns,
about 30 s more of one core over a first sync of Bitcoin (7.6 billion
lookups). Each growth of the window then places every key again, since
the count of slots changes: 57 to 60 ms for 1,000 keys a chain in a
window of 6 chains, as with the power of two.

The keys of a chain are also on the drive, so that a start does not
derive them again: `window-N.dat`, 12 bytes a key by rising index, and
`window`, a line for each chain with its label, `u` and its end:

```
haskoin-indexer-wallet-window 1
chain 4 100999 receiving
chain -1 99999 change
```

A growth appends its keys to `window-N.dat` and has them on the drive
before it writes `window`; keys past the end that `window` gives are
cut at a start. A start refuses a store that holds blocks when `window`
is missing: a window derived again would not be checked against the
seen set below. When a new key enters the window, the index checks it
against the seen set: a key that a folded block paid is _unknown_. Its
history is in blocks that the store did not keep for it, so the answers
refuse it alone, and it is not a use. The file `unknown` holds these
keys, 13 bytes each: the key and the reason (0: the seen set held it;
1: two watched addresses with different scripts have it, below).

A start reads `window-N.dat` of each chain as bytes and makes the table
of all chains once, at its size, from them; a first start derives the
keys of each part of a chain into bytes on its core. No value of the
heap is made for a key, so the start holds the window and the bytes of
its files, and no more ("Measured", the start). Rejected: a list of the
keys of each chain, 100 bytes a key on the heap, which took 3 accounts
to a peak of 59 MB for a window of 24 MB, and copied the arrays of the
table at each chain.

**The whole script.** A key is 12 bytes of the SHA-256 of a script, so a
stranger's script can have the key of a watched address: about 1 in
10^14 for an account, against the 4 billion outputs of a chain, and some
2^96 hashes to make one on purpose. The key alone would then add to the
wallet a payment that it cannot spend. So an output pays a watched
address only when its key is watched and its script, after the token
prefix of Bitcoin Cash, is the script of every watched address of that
key (`Window.isWatchedScript`; `Window.watchedOutput` on the outputs of
a block). The same question decides the kind of a transaction, the
uses, and what a block changes for each address, so a spend of an
output is the wallet's exactly when the output was. The window keeps no
script: when a key matches, the script of each index that has it is
derived again from the account key, 25 µs ("Measured"). A key matches
only at an output of the wallet or a spend of one, so an output that
does not pay the wallet costs what it cost before. Rejected: the scripts
kept with the keys, 20 bytes a key, 2 MB a chain in memory and on the
drive, and a new format of `window-N.dat`.

Two watched addresses with different scripts and one key (about 1 in
10^18 for four chains, and nobody chooses the addresses of an account)
cannot share one record, and no script matches such a key: when the
second of them is added to the window, the key becomes unknown with the
reason 1, written before the window, as every unknown key is. Such a
key counts for no use: the uses that it had moved `u` where they
reached, and those past the gap are dropped. A start, which counts the
uses again from the address records, then finds the same `u`.

#### The tip layer

A block of the tip layer holds its line of `blocks.dat`, the kind of
each transaction that the wallet keeps, their records, what it changes
for each watched address (its _effects_), and its _key sets_: the keys
of its outputs and of the outputs that it spends, sorted, each key
once, 12 bytes each. A transaction is a _wallet transaction_ when an output, or an
output that an input spends, pays a watched address (its key and its
whole script): the REST interface gives the spent outputs, so a spend
is known by its script. It is a
_spender record_ when it spends an output of a wallet transaction and
is not one: the answer of a wallet transaction gives the spender of
each of its outputs. A spender record's own outputs are not followed,
until a key that it pays enters the window: the block is read again, and
the spender record becomes a wallet transaction.

A block is read in passes until a pass keeps nothing new and moves no
`u`: a child before its parent, which Bitcoin Cash allows, is kept at
the second pass. When a pass makes keys enter the window, before the
next pass: every block of the layer from the earliest whose key sets
hold one of them is read again, in passes, through the node; then each
key that joined and has an address record in the store has a use; then
the caller's pass over its mempool; then the new keys that the seen set
holds become unknown. Uses that these find make more keys enter: one
more round for them. What the blocks read again change for each
address is computed after the last round: a key of a later round may
have been paid before the earliest block of the first, and spent after
it.

The tip layer folds when it holds 244 blocks: the oldest 144 go to the
store, and 100 stay, as in the whole index.

**Larger folds far behind the node.** A fold costs about 15 syncs to the
drive whatever its size, and a first sync of Bitcoin makes about 6,800
folds of 144 blocks: about 100,000 syncs. So while the index is far
behind its node, more than 4,032 blocks below the best block that the
RPC names for the read, the layer folds when it holds 532 blocks, and
432 go to the store: 3 times fewer folds, with the same writes in the
same order and one commit each. The best block of the read, not the
node's headers: a node that downloads the chain has its headers days
ahead of its blocks, the download is then the limit, and larger folds
would only keep more blocks on a pruned node. Below the threshold, a
catch-up makes 28 folds of 144 blocks at most (4,032 / 144): every
ordinary start folds as before. The price is the size of the layer, up
to 531 blocks in place of 243: their key sets on the drive (below), 0.72
GB on Bitcoin and 2.4 GB with full blocks of Bitcoin Cash; the ids that
the follower keeps of their transactions, about 79 MB on Bitcoin ("The
follower of wallet mode"); and the blocks that a pruned node keeps above
the folded height ("Driving the node"). Both numbers are settings of
`Wallet.Index`, which the specs lower.

A fold takes every block of the layer but the newest 100. The follower
folds after each block, so a fold finds 100 + 144 or 100 + 432 blocks
and takes 144 or 432, but at the first block within the threshold: the
layer may then hold up to 531 blocks, and the fold takes up to 431 of
them, which leaves 100, as every fold does. Rejected: folds of 1,008
blocks, about 1,300 folds fewer again for a layer twice as large again;
and folds of 144 at the switch, one after the other while one is due,
which commit twice and leave up to 243 blocks.

**The key sets on the drive** (`Haskoin.Indexer.Wallet.Tip.KeySets`). A
block of 32 MB of Bitcoin Cash pays up to a million keys: the key sets
of 243 such blocks held 1.2 to 2.6 GB of memory ("Measured"), against
some tens of megabytes for the rest of the index, and the layer holds up
to 531 blocks far behind the node. They are read only when keys enter
the window, a search of a few pages in each block, and by a fold, once,
in order. So the sets of a block are written to a file of the folder,
which is mapped into memory, read only, and whose name is deleted at
once: they read as any bytes, the system keeps their pages in memory or
drops them as it does for any file, and the room of the file on the
drive goes when the collector unmaps the sets of a block that left the
layer. The cost: a search reads back from the drive the pages that the
system dropped: 338 ms instead of 94 in one measure of 1,000 keys in 100
blocks of 32 MB ("Measured"). A full drive or a mapping that fails
throws before the step that connects the block writes anything; an error
of the drive on a mapped page ends the program (`SIGBUS`), and a start
reads the tip layer again from the node. A stop leaves no file; a stop
between the write and the deletion of the name leaves a file whose name
ends with `.new`, which a start of the store deletes. Rejected: a file
kept open for each block, read at a place (up to 532 descriptors,
against a limit of 1,024 on many systems); a filter in memory that may
answer yes for a key that the block does not hold (still 531 MB at 1
byte a key); and no sets, with the whole layer read again from the node
whenever keys enter, up to 7.8 GB on Bitcoin Cash.

The sort of the sets and their write are two steps
(`sortedKeySets`, `mappedKeySets`). The follower sorts them in the
reader thread of the block ("Reading through REST", "A range"), and
writes and maps them in its thread of the steps, before any other write
of the step: a full drive still throws before the step writes anything.
The sorted sets wait in memory only until then, with the few blocks
that the readers hold ahead: on Bitcoin Cash, about 11 MB for each
block of 32 MB.

#### The wallet store

The folder of a generation holds, besides the files of the window:

| File | What it holds |
|---|---|
| `manifest` | which files hold the store and how much of each; written last, its rename commits a fold |
| `blocks.dat` | a line of 180 bytes for each block up to the folded height, the format of the whole index |
| `records.dat` | each transaction that the wallet keeps, whole, by its number |
| `records-keys.dat` | the table of first keys of `records.dat` (`Haskoin.Indexer.Files.Sorted`) |
| `txids-N.dat` | for each record by its id: the id (32), its number (4, most significant first), the position of its first output in its block (4) and its kind (1) |
| `spenders-N.dat` | for each output of a wallet transaction that a folded block spends: the number of the transaction, the index of the output, the number of the spender and the index of its input, 4 bytes each, most significant first, sorted |
| `addresses-N.dat` | the record of each watched key that a folded block paid, the format of the base address file of the whole index |
| `journal-N.dat` | what the fold of each block that may be undone changed |
| `recent-ids`, `left-ids` | ids of 32 bytes, sorted: those that the store does not hold yet, and those of transactions that left the chain or the mempool, which the store does not hold |
| `carried-ids` | during a new first sync only: the height that it must read again, 8 bytes, then the ids of 32 bytes, sorted, that the generation before held ("A new first sync") |
| `frozen.dat` | during a new first sync only: the lines of `blocks.dat` of the generation before |
| `seen-*` | the seen set ("The seen set"), whose manifest is in `manifest` |

`N` is the number of the commit that wrote the file. The files with a
number are small and written whole at each fold, the others appended
to; a start cuts `blocks.dat` and `records.dat` to the counts of the
manifest and deletes every file of a store that it does not name. The
manifest is text:

```
haskoin-indexer-wallet-store 1
commit 12
blocks 241
records 18215 30 17980
txids 12 26
spenders 12 9
addresses 11 2013
journal 12 4410
seen
haskoin-indexer-seen 1
...
```

`blocks` counts the lines of `blocks.dat`. `records` gives the bytes of
`records.dat`, of its table, and where the last block of the table
starts, which the next fold goes on from. Each of `txids`, `spenders`,
`addresses` and `journal` gives the number of its file and its count of
records, or of bytes for the last two.

**The lines of `blocks.dat`.** A line is the one of the whole index
for the block, numbers of transactions and outputs, fees, weight and
work included, but for its places in the node's files, which mean
nothing to a pruned node: the file and the offset of the block are 0,
its size is kept, as the answer of a block gives it, and the place of
its undo data is all zero, which the reader of the file takes for no
undo data. The spec of the store
checks this, line by line, against the whole index of the regtest
chain.

**A record.** Its number (4 bytes, most significant first, so that the
file is sorted by number), the count of the bytes that follow (4), its
kind (1: 0 a wallet transaction, 1 a spender record), its index in its
block, the position of its first output among the outputs of its block
and the size of its bytes (4 each), its bytes, the count of the outputs
that it spends (4) and, for each in the order of its inputs, its amount
(8), the size of its script (4) and its script. Numbers but the first
are least significant byte first. The id is the hash of the bytes. A
transaction has the number that the whole index gives it, its rank in
the chain, so the address records hold the numbers of the whole index.

**Memory.** An open store holds the number of the first transaction of
each folded block (4 bytes a block), the tables of first keys of its
sorted files, its journal, the first 12 bytes of the id of each of its
wallet transactions in a key table, and the tables of the seen set. The
lines of `blocks.dat` are read when asked.

**Readers.** The answers read the wallet from many threads while the
follower folds, undoes and merges the seen set, so a wallet that the
follower published keeps the answers of its moment until its last
reader is done, as the open index of the whole index does. Every read
of the store gives its place (`pread`), and threads share its
descriptors. Each commit opens the files with a number anew, and a
snapshot of the seen set, and counts their readers; the commit after it
deletes the files, and they close when a newer wallet is published and
their last reader is done. `blocks.dat` and `records.dat` only grow
under the readers: an undo does not cut them, its manifest counts less,
a start cuts the rest, and the next fold writes over it. That fold waits
until no reader holds a wallet from before the undo: the publication
after an undo returns only then. The wait is no longer than the longest
question: a reader computes its whole answer, to the bytes that the
client gets, before it lets go of the wallet, and the answer is sent
after, so a client that reads slowly holds nothing. No limit of time is
set, as the fold cannot go on while a reader reads the lines that it
writes over; an undo of a folded block comes from a reorganisation
deeper than the tip layer. One variable holds what the answers
read at one moment, the wallet with the mempool and the state of the
follower, and the readers' counts are those of the store. The head of
`Haskoin.Indexer.Wallet.Index` gives the contract for the follower and
the routes.

#### The fold and the journal

A fold takes every block of the tip layer but the newest 100: the 144
oldest, or 432 while the index is far behind its node ("The tip layer").
It appends their lines to `blocks.dat` and their records to
`records.dat` and its table, writes new files of ids, spenders,
addresses and journal, adds the keys of all their outputs to the seen
set, then writes the manifest that names all of it: its rename commits
the fold. The files of the commit before are deleted after. The changes
of an unknown key lose the spends of outputs that its record does not
hold, so that the journal undoes exactly what the fold did; an unknown
key with no record whose spends are all such outputs gets no record.

The journal holds, for each folded block that may still be undone, its
height, where `records.dat` and its table ended before its records,
and, for each key whose record it changed, the outputs that it paid and
those that it spent, each with its spender: 16 bytes an output, 4 a
spender. That is enough to undo the block: every transaction of a block
has a number from its first one on, which no transaction before it has.
Rejected: the old bytes of each record that the block changed, which
for a busy address would be hundreds of kilobytes, 288 times. The
journal keeps the folds of the newest 288 blocks on a node that keeps
its blocks, and those of the blocks from the prune height on a pruned
node.

When the node disconnects a block, its ids go to `left-ids`, then it
leaves: from the tip layer, or, when the layer is empty, from the store,
by its journal entry, committed as a fold, that leaves its lines in
`blocks.dat` and `records.dat` past the counts of the manifest
("Readers"). The seen set keeps its keys.
A disconnect below the journal is refused: the caller answers it with a
new first sync.

**The order of the writes.** An id that `hw` may hold must be, after a
stop at any moment, in a record, in `left-ids` or in `recent-ids`. And a
start must not take an unknown key for a whole one. So:

1. A new block, or uses that the mempool counts: `unknown`, then the
   keys of the window, then `window`, then `recent-ids` with the ids of
   the new records, before the follower publishes it. The new records
   are those of the block, and those that keys which enter the window
   add to blocks of the tip layer read again: after a stop the tip
   layer is empty until the node gives its blocks again, which it never
   does for a block that left the chain meanwhile.
2. A fold: its files, the run of the seen set, the manifest; the
   follower publishes; then the folded ids leave `recent-ids` and
   `left-ids`: the store answers them. A start also drops from both the
   ids that the store holds. So `left-ids` keeps the transactions that
   no block of the chain holds any more, and does not grow with each
   reorganisation whose transactions come back in the new branch.
3. The node prunes only up to the folded height, after the fold.
4. A disconnect: `left-ids` first, then the block leaves, then its ids
   leave `recent-ids`.

After a start, the ids of a block of the tip layer that left the chain
while the indexer was stopped stay in `recent-ids`, in no record: the
node never gives that block again. The follower gives them to
`left-ids` once its tip layer has reached the node's chain and it holds
the node's mempool; until then the wallet knows such an id as no
transaction.

A fold, an undo or a merge of the seen set is refused only before its
commit, so that the follower may run it again from the wallet it holds.
After the commit, the store opens the files that it wrote; when they do
not read back, which only a change of the drive behind it can cause,
the step throws: no wallet in memory matches the drive, and a start
opens what was committed. A call that runs several merges gives the
wallet of the last that committed, with the reason why the next one
failed. A step of a merge written apart, in another thread, is
committed on the wallet of the moment, never on the one that it was
written from, and only when no commit came between ("The tree of runs"
of "The seen set").

The head of `Haskoin.Indexer.Wallet.Index` gives this order for the
follower. The spec of the cases stops a run at each of its writes, on a
chain with folds, an unknown key, a spender and a reorganisation below
the fold: each start finds the store as before the step or after it,
and goes on to the same files as a run that did not stop. It does so
again with larger folds far behind the node and a fold at the switch,
as do the spec of the follower's stops and the crash spec of the seen
set, with a few larger folds before smaller ones.

#### What the wallet index gives that the whole index does not

For a watched address that is not unknown, the balance, the
transactions in their order, the coins in their order and each wallet
transaction are those of the whole index. The spec of the wallet index
checks this on the regtest chains of both programs, with the node's
branches connected and left, and folds in four places: the record of
each watched address at every height of the main chain, against the
history that the node's own description of the chain gives, and the
answers at the last block against the whole index. A spender record
differs in one way: its outputs have no spender, as the wallet does not
follow them. And a stranger's script with the key of a watched address
would differ, by design: the whole index names an address by its key,
wallet mode by its whole script ("The whole script"), as haskoin-store
does. The addresses of the fixtures go to the chains in the order of
their first payment, so most enter the window before it; but in each
chain of four addresses or more, which the fixture of Bitcoin Core has,
the address paid first is placed past the window of that payment. It
enters the window after the block that paid it, which is read again
from the tip layer, or is unknown when the block was folded before; the
comparisons check every address that the window watches and that is
not unknown. The spec of the cases has more such chains, made by hand.

#### Measured

Measured on 2026-12-08 with the benchmark `wallet-index`, in a release
build, at a load of 1.5 to 2.2, A B B A:

- **The window.** 100,001 keys a chain: 3.3 MB of memory for one chain
  (1.2 MB of keys and 2.1 MB of slots), 13.2 MB for 4 and 57.6 MB for
  20, 2.9 MB a chain, as 2 million keys fill more of their slots, a
  power of two; the live heap held the same, within 34 kB. Since the
  slots are exactly twice the keys, 2.8 MB a chain (1.2 MB of keys and
  1.6 MB of slots), whatever the count of chains. On the
  drive, 12 bytes a key: 1.2 MB a chain, 24.0 MB for 20.
- **The start.** On 2026-12-09, on regtest, an index of 3 accounts (6
  chains of 100,000 keys and more, 600,006 keys): the window takes 24.0
  MB, 40 bytes a watched address (12 of key, and 2^21 slots of 8 bytes,
  the power of two at least twice the keys), so each account of 200,000
  addresses adds 5.6 to 8.8 MB, by the power of two. Since the slots are
  exactly twice the keys: 16.8 MB, 28 bytes a watched address, and 5.6
  MB an account. The opening of the
  wallet alone, with 4 threads of the runtime, in a build with `-O1` as
  the release: before the keys stayed bytes, 557.5 MB allocated, a
  largest live heap of 58.9 MB and 191 MiB that the runtime held; after,
  32.1 MB, 24.1 MB and 56 MiB. A first start, which derives the keys:
  81.7 MB and 241 MiB before, 31.3 MB and 115 MiB after. The program
  that follows its node, 15 s after it has the node's chain: 217 and 219
  MB resident before, of which 135 and 139 MB of pages that the runtime
  freed lazily (`LazyFree` in `/proc/PID/smaps_rollup`: the system takes
  them back only when it needs memory); 81 and 83 MB after, 3 to 5 MB
  of them freed lazily; the largest live heap 59.1 MB before and 25.7
  MB after. The memory that the program writes itself stays 49 to 53 MB
  (`Private_Dirty`): the live heap, 25 MB, 24 MB of it the window, and
  the runtime's areas of allocation, 4 MB for each thread of the runtime
  that runs (14 MB less with `+RTS -A1m`, which the program does not
  set: the whole index allocates more). A first sync of testnet4 with
  `+RTS -A1m` took 158 and 162 s against 161 and 170 s, and ended with
  92 and 106 MB written against 202 and 215 MB; the derivation of a
  window of 100,000 keys took 0.85 s against 0.73 to 0.74 s (2026-12-11,
  A B B A). The binary is 24 to 27 MB more
  of pages that the system shares with its cache of files.
- **The add.** On 2026-12-09, on testnet4 with `--node`, a start that
  adds an account of 2 chains, which blocks paid long before, to an
  index of one account, stopped once it follows the node, in a build
  with `-O1` as the release and the threads of the runtime of the
  program (`-N`, 24): 27.4 GB allocated, a largest live heap of 44.7 MB,
  238 MiB that the runtime held and 225 MB resident (a second run: 53.2
  MB, 229 MiB and 222 MB). A start of the same
  index that adds nothing: 98.6 MB, 33.4 MB, 152 MiB and 91 MB. Most of
  the allocation is the derivation, 6.4 GB a chain, which runs twice for
  each added chain: for the question, then at the open, which does not
  take the keys of the question, since a start after a stop that
  followed the yes asks none. Before the keys of the added chains stayed
  bytes, the add held a largest live heap of 109.8 MB, 388 MiB and 391
  MB resident; the check of the seen set alone held 24 MB more than the
  store, in lists of indices and places, and holds 4.4 MB more. The
  answers for the 4,000 first addresses of the four chains, 5 of them
  refused, and the 27 files of the index were the same before and
  after, byte for byte.
- **The derivation.** The first window of a chain of an extended public
  key, 100,000 keys: 2.05 s on one core, 20 µs a key, and 0.72 to 0.75 s
  on four, each with as many threads of the runtime (`-N1`, `-N4`). With
  `-N` on a machine of 24 cores, as the program runs, 3.0 s and 1.6 to
  1.8 s; on four cores with one thread that collects (`-N -qg`), 1.3 s.
  The derivation allocates, and its collections stop all 24 threads:
  64 kB a key, 6.4 GB for the chain (testnet4, 2026-12-09, `-O1`).
- **A lookup.** In the outputs of a block as the scan writes them: 12 to
  13 ns, a hit or a miss, in a window of one chain; 16 ns a hit and 24
  ns a miss in a window of 20 chains, whose 58 MB do not fit the cache.
  No byte allocated. Since a hit checks the whole script ("The whole
  script"), a hit costs 635 to 696 ns and allocates 11,896 bytes, and a
  miss 16.8 to 17.1 ns with no byte allocated, in a window of 6 chains
  (2026-12-11, release build of 7608faf, A B B A).
- **A block.** 3,001 transactions, 6,001 outputs and 6,000 spent
  outputs, to a wallet of two chains: 1.3 ms and 2.1 MB allocated when
  no output pays a watched key; with 10 outputs that pay one, 5 wallet
  transactions, 37 to 43 ms on an ext4 drive and 8.3 to 8.7 ms in a
  folder in memory: the files written with a flush to the drive (the
  window, which the uses grew, and the recent ids) take the rest. Its
  key sets are 144 kB, on the drive ("The key sets on the drive").
- **The whole script.** Against the build before it, A B B A, at loads
  of 1.6 to 13. A miss costs what it did: 13.2 and 13.6 ns before, 13.5
  ns after, in a window of one chain (18 ns at a load of 9); 25.5 ns
  before, 24.3 and 25.1 ns after, in a window of 20 chains. The block
  above that pays no watched key: 1.0 to 1.4 ms before, 0.9 to 1.7 ms
  after, and 336 bytes more allocated. With 10 outputs that pay the
  wallet, in a folder in memory: 8.2 to 13.2 ms before, 7.0 to 11.2 ms
  after, and 20.2 MB allocated instead of 36.1 MB, since the keys that
  a growth adds are now listed from the end of the chain, not from its
  first key. A match, on a chain of an extended public key: 25 µs for a
  script, 27 to 38 µs for an output of a block, almost all of it the
  derivation of the script.
- **A fold.** 144 blocks of one transaction each: 67 to 82 ms, and 41
  kB written, with 0 or 5 blocks that pay a watched key; with 10,000
  wallet transactions in the store, 68 to 75 ms and 841 kB written, as
  the files of ids and of addresses are written whole. The cost of the
  seen set for blocks of the size of Bitcoin's is in "The seen set".
- **The tip layer.** Blocks made by `wallet-index tip`, connected to a
  wallet of two chains: each transaction spends one coin, with an input
  script of 106 bytes, and pays addresses that no chain watches. The key
  sets in memory, against the same on the drive ("The key sets on the
  drive"), A B B A at a load of 1.4 to 1.7, with 4 threads of the
  runtime. 100 blocks of 32 MB of Bitcoin Cash, of 899,101 outputs and
  8,991 spent outputs each, whose key sets are 1.09 GB, on 2026-12-09,
  pinned to the 8 performance cores: a live heap of 1,096 MB before,
  6.8 MB after; 3.06 GB resident before, 1.23 GB after, which the
  runtime keeps of its heap after it made and read the blocks; a
  connection 62.9 and 65.0 ms before, 73.6 and 74.8 ms after, as it
  writes the 10.9 MB of key sets of its block; 1,000 keys that enter the
  window, looked for in each block, 90.8 and 93.5 ms before, 338.3 and
  94.2 ms after. The run of 338.3 ms had 1,791 major page faults at its
  end, the other none: other programs had filled the page cache, and the
  system had dropped pages of the key sets, which the search read back
  from the drive, about 0.14 ms a fault. Runs with 177 and 590 such
  faults took 114.3 and 183.5 ms; the binary read from the drive costs
  the search no time (5 major faults with the sets in memory). 243 such
  blocks, once each: key sets of 2.65 GB; a live heap of 2.65 GB and
  6.0 GB resident before, 6.9 MB and 1.23 GB after; with 2 outputs a
  transaction, 282,000 a block, 1.23 GB of key
  sets, 1.24 GB of live heap and 4.1 GB resident before, 6.9 MB and 1.31
  GB after. 243 blocks of 1 MB of Bitcoin, of 8,809 outputs each, whose
  key sets are 38.5 MB: a live heap of 45.4 MB before, 6.9 MB after;
  143 and 144 MB resident before, 113 MB after; a connection 1.1 and 1.2
  ms before, 1.4 ms after; the growth 93.4 and 94.3 ms before, 101.8 and
  101.9 ms after.

### The answers of wallet mode

**The problem.** `hw` asks wallet mode the questions that it asks
haskoin-store, and takes an empty answer for an address as an address
that was never used: it gives that address out again, and counts no
coin on it. A wallet index holds the past of its watched addresses only.
An index that answered "nothing" for an address that it does not know
would hide a user's coins, silently. So each answer is the whole index's,
byte for byte, or a refusal that says why.

**The design.** The answers are the `Answers` of the whole index, read
from a wallet index (`Haskoin.Indexer.Wallet.Web.Answers`), and the
routes, the gate, the limits and the JSON are the whole index's. The
mempool goes over the chain with the functions of the whole index, so
the unconfirmed balance, the order of a list and the spenders from the
mempool are the same. The lists of a wallet are whole, so a page is cut
from the whole list, where the whole index reads only the page.

| Route | Wallet mode answers | Refuses |
|---|---|---|
| `/block/best`, `/block/heights`, `/block/latest` with `notx` | every height, from the lines of `blocks.dat`; `tx` is empty and `outputs` is 0: the store keeps no coinbase, and `hw` reads neither | the same without `notx`, which asks for every id |
| `/transactions/block/HASH` | a block of the tip layer, read again through the node: each transaction whole, the spenders of the outputs of the wallet transactions | a block below the tip layer, and one that the node no longer holds |
| `/transactions`, `/transactions/raw` | the mempool, then the records; a left id is left out, as haskoin-store leaves out what it does not hold, and so are the id of a transaction that the node took from `POST /transactions` in the last 60 s, and an id of the node's mempool while the node is behind the index | any other id |
| `/address/balances`, `/address/ADDRESS/transactions`, `/address/unspent` | a watched address, and an address that was never used | an unknown address, and an address that is not watched and may have been used |
| a start at a hash | a transaction of the mempool or of the records, a block of the tip layer; no start for a left id, nor for an id of the node's mempool while the node is behind the index | any other hash |
| `POST /transactions` | a transaction of the records is in a block, as the whole index answers; any other goes to the node, and the answer goes at once; the routes keep the id of one that the node took for 60 s (`Wallet.Web.Handed`) | |
| `/health` | the checks of the whole index on the newest block of the wallet, with the node's peers before the indexer follows the node, and the refused addresses and a first sync; not well until a sync has ended ("During a sync") | |

Every refusal of the last column but those of the blocks, and
`POST /transactions`, also holds for every question until the first
sync of the index, or a new first sync, has ended ("During a sync"
below). The blocks and `/health` are answered then too.

**During a sync.** Until a sync has read the node's whole chain, an
address whose blocks the index has not read would be answered as never
used, and a transaction that it has not read as unknown, which
haskoin-store, whose index is never partial by design, does not do:
the whole index serves only once its first build is over. `hw` asks
`/health` before any other question, and syncs with no index that is
behind, but another client would be misled. So from the first start
(the file `first-sync` of the generation) or from the start of a new
first sync (its file `carried-ids`) until the sync has ended, every
question about addresses and transactions, the transactions of a
block, a start at a hash and `POST /transactions` are refused, with one
sentence (`Wallet.Web.Refusals.syncRefusal`): which sync runs, how far
the index has read of the node's best header, in the words of the
program's progress lines, and that the index answers once it has the
node's chain. Both marks are files of the index: a stop does not end a
sync, and a later start refuses until it has ended. A sync ends by the
rule of the end of a new first sync (`Course.newSyncEnd`): the index is
at the node's best block, the node has every block of its headers and
is past its first download, and the indexer has read the node's whole
mempool. A node of regtest counts as past its first download, since a
node of a new chain with no peer stays in it until a block is mined; the
first sync also waits while a peer feeds such a node (`nodeDownloads`).
A peer that the node finds only after the index's first look comes too
late: the sync has ended at the node's chain as it was, as on a new
chain. A later start of an index whose sync has ended reads the
blocks that came meanwhile and answers as an index behind its node,
which `/health` says, as haskoin-store does. An index of a version that
wrote no mark is past its first sync. The blocks are answered during a
sync: a height is answered only once the index has read it, as
haskoin-store answers a height that it has. `/health` is how a client
learns the state: until the sync has ended it is not well, at any
height, and its warning is the sentence of the refusal but for its last
part (`Wallet.Web.Published.syncSentence`). One fact, the mark of the
sync as the follower last gave it (`Published.syncing`), decides both,
so `/health` is never well while a question is refused for a sync.
Without it, `/health` was well up to 3 blocks below the node's headers
and while the indexer read the node's mempool, at the end of a sync
that the routes still refused, and `hw` failed with the refusal: on
regtest, with a node held 3 blocks below its headers, 102 of 175
moments. haskoin-store-data counts the blocks, the last block, the
peers and the database, and no state of a sync, and `hw` explains only
those checks; so the check of the blocks fails, with `max` -1: no block
behind is allowed, and not even none. `hw` then says that the index is
N blocks behind the chain it knows, 0 at the very end; the warning,
which `hw` does not show, says the rest. The status of a refusal is that of the others, 400
with `user-error`: haskoin-store's `behind-fleet` (503) says "not now",
but its message is fixed, and the sentence of how far the sync is
would be lost.

**A transaction that the routes publish.** The node announces it to the
follower a moment after it takes it. `hw` asks for it at once, and then
once a second for 10 s, until the server lists it: haskoin-store and the
whole index answer the publication without a wait too, and leave out the
id until they hold it. Wallet mode refuses an id that it does not hold,
and `hw` took that refusal for a failed sending, although the node had
the transaction. So the routes keep the id of each transaction that the
node took from them, for 60 s, six times the wait of `hw`, and leave it
out until the follower holds it. An answer to the publication that
waited until the follower held the transaction was rejected: it held
the readers of the wallet index meanwhile, which the follower waits for
after an undo, and past its bound the next question was refused again.

A refusal is the error of haskoin-store for an error of the user: status
400, `{"error":"user-error","message":...}`, and a sentence that names
the address, the id or the hash. The command of `hw` fails with that
sentence in its message, so the user learns why. The log of the server
gets no line for a refusal: it would name an address of the user. A question about several addresses
is refused whole, by the first refused one: a part of an answer would
look like the whole.

**The rule for an address.** An address is watched when its script is
the wallet's, as an output pays the wallet ("The whole script"): its key
alone would give a stranger's script with the key of a watched address
the past of that address. A watched address that is not unknown is
answered. An unknown address is refused, with the way out: a new first
sync. An address whose key two watched addresses with different scripts
have is refused, whatever its script: no record holds the past of each.
An address that is not watched is answered as never used when its key
is in none of the seen set, the key sets of the tip layer and the
addresses of the mempool: the seen set may hold a key that no block
paid, never miss one that a block did. Otherwise it is refused. These
hold the key of every output, the wallet's included, so a stranger's
script with a watched key is refused or never used, never answered with
the wallet's past. An address with no key, which no script can pay, is
never used, as in the whole index. The mempool layer is the whole
index's, which keys what it holds by the key alone: of what it holds for
the key of an address, an answer takes the outputs whose script is the
wallet's, their spends, and the transactions that hold one of them.

**What differs from haskoin-store.** A spender record has no spender
on its outputs. In the transactions of a block, the outputs of a
transaction that is not a wallet transaction have no spender, from the
blocks or from the mempool. A transaction that the wallet does not keep
and that is already in a block goes to the node, which answers that it
has it: wallet mode answers 202, where the whole index answers 200 with
its id. The spec of the answers checks every other answer against the
whole index, byte for byte, on the regtest chains of both programs, at
the last block and at a block before a fold, with and without
transactions in the mempool; and each refusal with its status and JSON.

**`/health`.** The checks are those of the whole index on the newest
block of the wallet, with the node's peers and best header, which the
indexer asks every 10 s from its start, while it reads blocks too
(`Follow.Node.watchPeers`). Until a first sync, or a new one, has
ended, `ok` is false at any height ("During a sync" above). During the
read of the blocks that came while the program was stopped, the best
block is below the node's best header, so `ok` is false while it is
more than 3 blocks below. Either way `hw` says that the index is N
blocks behind the chain it knows. Until the indexer has the node's
whole mempool, the report gives the node's peers, and `syncing` for the
mempool (`Web.Health.beforeFollowing`): `hw` 0.10 then says that the
server is still loading its unconfirmed transactions, and syncs nothing,
as with a whole index that counts no peer then. The report is `ok` in
that time, as haskoin-store's while its mempool is read:
haskoin-store-data counts the blocks, the last block, the peers and the
database, and not the mempool. Counting no peer, as the whole index
does, made `hw` say "it has no peer, and its last block is 946 days
old" for the whole of a first sync. Measured on 2026-12-09, on regtest
and on testnet4 with a mempool of about 50 transactions: `hw` said
"still loading" for 0.2 s at the end of a first sync, and at a start of
an index that has its chain, which `hw` took 0.3 s after the port first
answered. At the end of a first sync, it now says that the index is not
healthy instead, until the sync has ended.
The whole index reads a mainnet mempool of 32,000 transactions in 2 s
("Measured on mainnet" under "The mempool and the node"), and wallet
mode reads it the same way. The refused addresses
change neither `ok` nor the status: each reason is a sentence
of the warnings, one for the addresses that a deleted block paid and
one for those whose key another address of the wallet has, and a field
of the indexer's own, `wallet`, holds them for programs:
`{"refused-addresses": N, "first-sync": null}`, where N counts every
watched address of a refused key, or, during
a first sync, `{"height": H, "node-height": N}` in its place. `hw`
judges the checks and the state of Redis only, so it goes on syncing,
and stops at the refusal of an address that it asks. The log says the
warning of the addresses that a deleted block paid too, once the index
has the node's chain at each start and each time that their count
grows, for a user who reads the log of a service and not `/health`.

**One state a question.** A question reads one value from its first
read to the last byte of its answer: the value that the follower gave
the readers of the wallet index last ("Readers" in "The wallet index"),
held for the question, from which it takes the wallet, with the seen
set of its store's commit, and the mempool. The follower keeps its own
value; the routes take a function that picks in it what they read, and
the program gives them the network and the node once. The routes encode
an answer whole before the question ends, and none streams. A slow
question holds alive the files of its wallet's store and of its seen
set, which a later fold or merge deletes from the folder but the system
keeps open; and it holds back the first fold after an undo, which waits
for the questions on a wallet from before the undo. `/health` reads no
file of the store, and holds nothing.

**Measured** on 2026-12-08, release build, `-N4`, through the routes, on
2,000 made blocks of 1 to 3 transactions that pay 50 watched addresses
(1,871 blocks folded, 128 in the tip layer), the median of 200 answers:
the best block 3 µs; 100 blocks by height 141 µs; the transactions of a
block of the tip layer 22 µs; one transaction 7 µs, 100 transactions
0.8 ms, 100 raw 81 µs; the balances of the 50 addresses 1.1 ms; the 100
newest transactions of one address 0.23 ms, all of them (22 kB of JSON)
0.64 ms; its unspent outputs 0.21 ms; an address never used, which reads
the seen set, 71 µs. The unspent outputs of the 50 addresses at once,
765 kB of JSON, took 11.7 ms and allocated 92 MB: the view reads and
decodes the record of an output's transaction once for each output.
These were measured before the comparison of the whole script. On a
chain of an extended public key, each watched address asked, and each
entry of the mempool at its key, now costs one derivation of a script
more, 25 µs ("The whole script"): about 1.3 ms more for the balances of
50 addresses (computed, not measured through the routes).

### The follower of wallet mode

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
regtest the first download counts only with a peer: a node of a new
chain, with no peer, says that it downloads until a block is mined, and
has nothing to get. Until then the log says why, then how far the index
has read every 30 seconds, by the rule of a new first sync that waits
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
restart. A fixed margin of 5 seconds missed a node replaced up to 6
seconds after the old one started, as when a node dies at once and
another starts; and a margin that the slowest answer needs misses more.
A failure to reach the node between two looks needs no rule of its own:
the same node, back, has the same start, and another has another. A node that a start refuses ends the follower with the sentence of
the start, and the program with code 1. Else the follower goes on in
place, with the kind of the node now, and keeps what it knows of the
blocks that the index read. It stays subscribed to the node's
notifications, whose follower reads the whole mempool again, as after
each loss of the notifications. The notifications may then come from
another node than the RPC that answers: a proxy or a balancer in front
of two nodes, or a port that another node took during the restart. A
look at a restart then left the index on the chain of the node that
answered until the next notification, up to a block interval on
mainnet. So the follower looks again by itself, every 5 seconds, until
two looks in a row end at the same best block, and then waits for the
notifications again (`Looks` of `Follow.Course`): a quiet node costs a
few calls after a restart, and nothing more. A start again from the
first step would leave the follower of the notifications for a time,
and `/health` would count no peer while the node is behind. The node counts its uptime on
the clock of the system, and the follower on a clock that stops while
the computer sleeps: after a sleep, the follower checks a node that did
not restart, which costs a few calls. The check of the program in
`Follow.Node.watchFacts` sees only a node of another program.

**The chain.** At each wake, the follower asks the node for its chain
(`getblockchaininfo`):

- at the index's newest block: nothing;
- with less chain work than the last folded block: the node is behind,
  after `-reindex` or from an older copy of its folder, not on another
  branch. The index waits, reads nothing, answers from its blocks
  without the mempool ("What the routes read"), and on a node that it
  prunes, prunes it at each new best block past the budget to the
  block below the bottom of the journal. Such a node
  catches up through blocks that the index holds, which the index
  follows in no step: so while it waits, each block that the node
  connects wakes it, at most once a second, and once the node is level,
  the transactions that the node's mempool no longer holds leave the
  mempool layer, since those blocks confirmed them. The second keeps
  the follower out of a loop: with the hints of Bitcoin Cash Node, the
  follower of the node compares the mempool at each wake until the
  index stands at the node's best block, and names that block again,
  which wakes the follower at once; without it, a regtest node behind
  was called some 2,000 times a second;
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
every minute. Without this rule for the RPC, a node whose
`getblockhash` named another block at its best height than
`getbestblockhash` was asked again at once, about 100 times a second on
regtest (two requests each), and nothing said it. The first sync is a
step like the others: under such a REST, it stops at the first block of
another hash. Rejected: a check of
REST's hash at the best height alone, before the undo. A REST that names
the best block right and another branch below it passes it, and its
blocks would be connected, and folded, before the end of the reading.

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
144 blocks (2026-12-11), and that thread is the limit of a first sync.
So while the follower reads a range of blocks, a worker thread writes
the file of a step, and the thread of the steps connects the next
blocks. The worker lives for
the read of one range: every way out of it, a halt, a stop or a block
off the chain, cancels the worker and waits for it, and its result is
then never read. No step is in flight outside the read of a range, so
the undo of a folded block, the mempool and the close of the store
never meet one. The thread of the steps keeps at most one step in
flight, and decides by a pure function (`decide`):

1. after a block, it commits the step that has ended, and gives the
   next step that is due to the worker;
2. before a fold, it waits for the step in flight and commits it, so
   that the rule of one change at a time holds ("The seen set"); after
   the fold it gives the next step, and does not wait;
3. after a block, while the pile, the runs outside the merge of several
   steps that runs, holds more than 32 runs, it runs the steps that are
   due in line: a check of a key reads one block of 4 kB in each run;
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
moment. A fold may then wait for one step: 0.3 to 0.8 s on Bitcoin,
less the time to connect the blocks of one fold. Rejected: every step
that is due ended before the next fold, which hides little of a flush of
the base, about 100 s on Bitcoin; and folds that commit while a step is
written, which need names of files reserved outside the committed state.
The worker is one more thread that works during a first sync, on the
cores of `--cores`; it holds the memory of one step, as before.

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
index, the answers read no mempool: the balances, the transactions and
the unspent outputs come from the wallet's blocks only. The node's
mempool then belongs to its older chain, and may hold again transactions
that blocks of the index above the node confirm, which the answers would
count twice, or that spend outputs that those blocks spent; a balance
without its unconfirmed part is safer than a wrong one. The layer keeps
the node's transactions, and nothing is published or dropped for this:
once the node is level, the sweep takes out those that its blocks
confirmed, and the answers read the mempool again. Meanwhile an address
that only the node's mempool pays reads as never used, as each balance
reads without its unconfirmed part. An id of the node's mempool is then
left out of an answer that asks for it, and not refused (`heldBack` of
`Wallet.Web.Published`): `hw` asks for the parents of its pending
transactions at each sync (`recordStanding`), and took the refusal,
which says that the id is unknown, for a failure of the sync. A list
that starts at such an id starts at its newest entry. The ids are those
of the mempool layer, and those of the node's own list
(`getrawmempool`), which the follower reads again at most every 5
seconds while the node is behind (`heldIds` of `Follow.Steps`). The
layer alone missed a transaction that came while the node was behind:
on Bitcoin Core its notification waits behind those of the node's
blocks, one a second; Bitcoin Cash Node is compared only at the index's
best block; and at a start while the node is behind, the notifications
start only once the node is level. What `hw` 0.10.0
then sees, checked on regtest with a pending transaction that spends the
unconfirmed change of a payment P: its sync succeeds and shows the
balance of the blocks alone, as before P; P, which the answers leave
out, is dead in its history (`deadTransactions`); and the pending
transaction is in conflict (`deadAmong`). Once the node is level, the
next sync shows P unconfirmed again and the pending transaction out of
conflict. While the follower reads the node's chain by height, at a
first sync and at each start, `/health` names a first sync: the wallet's
newest height, and the node's best height, which the follower records
before it reads the blocks. A node that is behind the index, and a
follower that ended, are each a warning of `/health`, with the
follower's sentence: for a node behind, its height and the height of the
newest block of the index, which the user compares with it, and not the
height of the last fold, which decides that the node is behind.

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
sentence of a new first sync. While the index waited for the older
copy, the routes answered every watched address from the index's
blocks alone, with no transaction twice, although on Bitcoin Core the
mempool layer held again 20 transactions that those blocks confirm;
and in 10 seconds of that wait, the follower called the node 3 times
on Bitcoin Core and 40 times on Bitcoin Cash Node. Each start on the
pruned node logged the line of a node of the user's that prunes on
request once; no start logged it on the other nodes, nor on the pruned
node taken for one that the indexer runs, 10 more rounds. After each
round, once the state stood
at the node's best block with the node's mempool, every watched address
that is not unknown gave the transactions, the coins and the mempool
transactions of a ledger computed apart from the node's blocks and
mempool. The node's log showed no prune and no change of its network
on the nodes that keep their blocks, and the prunes on the pruned one;
no line of the follower named a watched address, its script or its
key. During each first sync, `/health`, sampled every 2 ms, named a
first sync short of the node's best height, never a height of the node
below the one of its start. A spec stops the follower at each write of
two scenarios, and between their steps, then starts it again, with each
of the two first mempool steps: the store ends as the store of a
follower that never stopped, and every transaction that an answer
showed is answered again or named among the left ids. It does so too
for blocks read in ranges, with a small policy of the seen set that
makes merges of one step, flushes of the base and a merge of a tier in
several steps beside the steps, in three fixed orders of the two
threads: the worker writes a step as soon as it is given, or only when
the thread of the steps waits for it, or at once but puts its result only when
the thread of the steps waits for it, so that a stop at a write between
two folds finds the whole file of a step that no state names. There the files of the seen set may
differ from those of a follower that never stopped, as a stop moves
where a range of the start ends, and so when the merges run; the
answers, the keys of the seen set and the rest of the checks are the
same, and no file of the seen set that its state does not name stays.
Another makes a merge of the seen set fail after a fold committed: the
follower reads every block after it and folds again, and a start then
finds in the seen set the key of every block that the folds took. The
spec of the merges beside the steps also stops the worker before it
writes and once its file is whole, refuses a step in the worker and one
in line over the bound, makes a write throw, ends the worker before it
gives its result, and bounds the pile at 2 runs. A third asks the
routes through the readers of the follower after each of 12 blocks and
12 transactions of the mempool: each answer is the answer of the routes
on the wallet and the mempool of that moment.

**Checked on testnet4.** A first sync from an empty folder to height
165,192, for 400 addresses of the chain with 103,451 transactions in
all, gave for each address the balance, the transactions and the
unspent outputs that the whole index gave at the same block. It ran in
four runs of the release build, the first three ended by a signal and
the next started again from the folder: 33 minutes in all, under the
load of other programs, so no timing.
The last run held 178 MB at most, and the folder holds 127 MB.

**Checked on mainnet.** On 2026-12-11, the release build of b742bea ran
wallet mode with `--node` on a Bitcoin Core node of mainnet that keeps
its blocks, on a quiet machine of 24 cores, with the three accounts of
the test wallet of BIP 39 and `--yes`:

| What | Measured |
|---|---|
| First sync, blocks 0 to 979,722 | 2,511 s (42 minutes) |
| Processor during the sync | 5,077 s, 2.02 cores on average |
| Largest resident memory | 942 MB (890 MB in the samples of the sync, one a minute, and 817 MB in those after it) |
| Largest memory written by the program (`Private_Dirty`) | 563 MB during the sync, 463 MB after it |
| The folder at the end | 7.47 GB, its largest size, of which 7.17 GB of the seen set (1.58 billion addresses paid, 64 bits) |
| `/health`, then a balance | 503 and 400 in each of 41 samples of the sync, 200 and 200 after it |

The night before, the same run of 7608faf, which did all the work of a
block in one thread, folded 144 blocks at a time, ran the merges of the
seen set in that thread and read with 4 connections, took 4,513 s with
1.26 cores on average. It held less memory: 745 MB resident at most,
and 313 MB written during the sync, 385 MB after it. The speed costs
memory: more blocks wait for the thread of the action, with their sorted
arrays; the tip layer is larger before a fold of 432 blocks; and the
worker writes a step while the blocks go on.

Then it followed the node for 15 minutes, and stopped on SIGTERM with
the exit code 0. The node kept its blocks and its network in each of
57 samples. Under the node's folder, the program opened only the
cookie, 4,020 times, to read it: no call that can write, and no lock
(`strace`). In the folder, only the node's own files changed (its log,
its fee estimates, its peers). The answers at height 978,084, the
height of a whole index of the same node, were those of the whole index
for the 90 addresses of the window that have transactions (one of them
only above that height) and for 50 that have none: 496 transactions,
60,043 fields, no difference; 4 transactions above that height were
left out. The whole index, opened
read-only by the benchmark `answers`, was unchanged after the check: the
same files, with the same sizes and times of change. Not tried: the node that the indexer runs, on mainnet.

### The program in wallet mode

The program `haskoin-indexer` runs both modes, with one path for what
they share (`app/`): the locks of the folders and the node that it runs
up to its start, with the program found or downloaded, the question of
`Managed.Choice` and the room on the drive (`NodeStart`); the server and
its stop (`Serve`); and the lines that it writes (`Lines`). `Main` reads
the mode of the folder (`Wallet.Mode.Start`), `WholeIndex` builds and
follows the whole index, and `WalletMode` runs wallet mode.

**The options.** `--wallet` asks for wallet mode at the first start of
an index, with the accounts in the file of `--descriptors FILE`, or on
the standard input with `--descriptors -`; `--fingerprint-bits` gives the
width of the seen set, 64 bits by default; `--yes` answers the questions
of wallet mode for a program with no terminal, but one: the question of
a node folder that holds the blocks of another, such as the node of a
whole index, is answered at a terminal only, since its yes lets the node
of wallet mode delete blocks that took days to download, and an option
given for the other questions of a service must not give it by the way
(`asking` of `Wallet.Mode.Question`, `nodeQuestion` of `WalletMode`);
`--new-sync`, at
a later start, reads the chain again ("A new first sync"). A
later start needs none of them: the index keeps its mode in `wallet` and
its accounts in the file `descriptors` of its generation. An option of wallet mode without `--wallet`, in a folder
that holds no wallet index, is refused: the mode is chosen once, at the
first start, and a start that forgot `--wallet` must not build a whole
index and download an unpruned chain. Wallet mode listens on 127.0.0.1
only, and refuses another `--host`: its answers are those of one wallet.

**The order of a first start.** The lock, then the mode file, then the
accounts, read and checked, then the test of hard links. Then what the
node is: with `--node`, its `getblockchaininfo` and its REST, and the
refusals of `Wallet.Node.Kind`, before any question; with the node of
the indexer, what its folder holds (`checkNodeFolder`). Then the question
before the first sync, then the question of `Managed.Choice` and of a
download, then the room on the drive (`Managed.Room.walletShortOf`, or
`walletIndexShortOf` beside a node of the user's, which needs the room of
the wallet index only; that room counts the key sets of the tip layer at
their widest, "The key sets on the drive"). Only then does the program
write the file of the accounts, the id of the index and the mode file,
and start the node. A start that a question,
a refusal or the room stopped leaves no wallet index, and the folder
still takes either mode. Rejected: the mode file at the yes of the first
question, which a no to the question of the node would have left behind.

**Why the index keeps its accounts.** The window grows from the keys of
its chains, and only the extended public keys derive the next ones, so
the index needs them at every start, after the user has deleted the
input. `Wallet.Kept` writes them in the form of the input, one descriptor
a line with its checksum, in a file of mode 0600 in a folder of mode
0700, as `hw` keeps `~/.hw`, and reads them back through the reader of
the input, whose checks they pass again. The files of the window name
each chain by its type, its branch and 8 bytes of the SHA-256 of its key
(`Wallet.Account.chainLabel`): they name no key, and a file of accounts
that derives other keys is refused by `openWallet`, never followed with
the keys of other chains. A later start that gives `--descriptors` again
goes on when they are the accounts kept, compared by their keys; a new
one is added after a question ("Adding an account"); one kept that it
leaves out stays, and the start says so (`Wallet.Kept.leftOut`): no
account is removed. One left in costs little and tells the node
nothing, since the index reads whole blocks; a new index of the others,
in another folder, drops it.

**The run.** The program opens the wallet index of the generation of the
mode file on `--cores` capabilities, 4 by default (below), then serves
at once: during a first sync, `/health` says how far it is, and the
routes refuse the questions about addresses and transactions until it
has ended ("During a sync"). The follower of wallet mode
(`followWallet`) runs beside the server, as the follower of the whole
index does. The follower writes no line of its progress, so the program
reads its state through the readers, every half second: on the standard
output, a line when the node's height is known, then one every 30
seconds at most while the index reads, and one when it has the node's
chain; then, in the log, a line at each change of the stage, such as a
node that falls behind the index and catches up again.

**The stop.** On SIGINT or SIGTERM, or when the follower ends on a
failure that lasts, the server stops first, as for the whole index
("Serve"). The follower is then told to stop, through a variable of STM,
and waited for, not cancelled: it ends where it is, turns the node's
network on again if it turned it off, and closes its connections to the
node's REST. Then the files of the index are closed, after the last
answer, then the connection of the routes to the node's REST, and the
node stops last. Bitcoin Cash Node waits up to 30 seconds for an open
connection before it stops, so none is left open. A stop by a signal
ends with the code 0, a failure with the code 1, as in the whole index.

**Tried.** On 2026-12-09, `hw` 0.10.0 ran against wallet mode on the
regtest chains of Bitcoin Core, with `--node` and with a pruned node,
and of Bitcoin Cash Node (`bench/check/hw_trial.py --wallet-mode`): a
payment in and out, a sending through the indexer, a stop and a start
in the middle, a reorganisation, a replacement on Bitcoin and a coin
with tokens on Bitcoin Cash; `hw` showed the balance, the transactions
and the coins that it showed through haskoin-store, and wallet mode gave
the answers of the whole index. On testnet4, from an empty folder, with
the release build, for the two accounts of a test wallet:

| | `--node`, a node that keeps its blocks | The node of the indexer, pruned |
|---|---|---|
| First sync | to height 165,569 in 171 s | to height 165,570 in 315 s, while the node downloaded the chain from a node of the same machine |
| Peak resident memory | 223 MB | 220 MB, and 2,587 MB for the node |
| On the drive | 71 MB | 73 MB, and 3.1 GB for the node |

For 100,000 addresses of each chain of the two accounts, 400,000 in
all, the balance of each, and the transactions and the unspent outputs
of each address that has a transaction, were those of the whole index
at the same block: five transactions of five addresses, spent. A start
of the first index, which had its chain, followed the node 0.7 s after.

### A new first sync

**The problem.** Three troubles of a wallet index have one way out, a
read of the whole chain again from its first block, with every address
watched whose past the index needs: a fork below the blocks that the
index can undo, which stops the follower; a node of the user's that
deleted blocks that the index had not read, which stops it too; and an
address that a block paid before it entered the window, which the index
refuses for good, since it does not read a folded block again. An
account with transactions, added to an index, needs the same read. The
sync runs in the folder of the index, with its one node: the index stops
answering for the time of the sync ("Rejected" below says why).

**The switch.** `--new-sync`, at a later start, asks its
question (`Wallet.Mode.Question.newSyncQuestion`: the accounts, what the
sync costs on this kind of node, and that `hw` cannot sync until it
ends), then, before the node starts:

1. `Wallet.NewSync.newGeneration` writes the folder of the next
   generation, `wallet-N+1`, beside the live `wallet-N`, which no
   reader opens meanwhile. Its module header says what the new
   generation keeps of the old: where each chain starts, the seen set
   (linked), the ids that a client may hold (carried), and the lines of
   the blocks that the old one read (frozen).
2. The file of the accounts goes into it, of mode 0600 from its
   temporary file on (`Build.Drive.writePrivately`).
3. A rewrite of the mode file names it live, with `reindex wanted` on
   the node that the indexer runs: that write is the commit.
4. The old generation is deleted. Each start deletes the generation
   folders that the mode file does not name
   (`Wallet.Mode.Folder.removeUnnamed`), so a stop at any step leaves
   one generation, whole: the old one before the commit, the new one
   after.

Before its first write, step 1 asks the drive for the room that it
writes (`NewSync.startBytes`): the frozen lines, which are the largest
part (the lines of `blocks.dat`), the keys of each chain from index 0 to
the end of its window, the ids, and 1 MiB for the small files. A drive
with less refuses the start, with nothing written. Once the old
generation is deleted, the new store grows back to the size of the old
one, so the sync needs no more room at its peak than the start wrote,
besides the blocks that the chain gains meanwhile and the key sets of
its tip layer, up to 531 blocks while it is far behind its node ("The
key sets on the drive"). A write that fails all the same, as when
another program fills the drive, ends the program with a sentence that
names the folder (`NewSync.startFailed`), before the commit: the old
generation stays live.

The switch runs at the start only, where the tip layer and the mempool
are empty, so the start of each chain comes from the seen set alone: an
address whose only use was in a block that the old generation had not
folded, or in its mempool, may enter the window late, during the sync.
It is then refused, as any address whose key the seen set holds when it
enters; never answered without its past (`Wallet.NewSyncSpec`).

**`-reindex`, once.** The node that the indexer runs has deleted the
blocks, and gives them again only with `-reindex`, which downloads them.
Bitcoin Core and Bitcoin Cash Node start the download over at each
`-reindex`, so the program gives it while the mode file says `reindex
wanted` only: at each start of the node, its starts after an end of its
own included (`Managed.Node.withWalletNode` asks for the arguments at
each start). Once the node answers, the field says `started`, and no
start gives the option again; a stop between the start of the node and
that write gives it once more, before any download that counts. The
indexer never restarts a node of the user's: on one with `prune=1`,
which lacks the first blocks, the follower waits, with the stage
`BlocksGone` in the log and in `/health`, and prunes nothing, until the
user starts that node again with `-reindex`. A node of the user's that
keeps its blocks gives them again through REST.

**The frozen lines.** The seen set of the new generation starts with
every key of the old one, linked. A fold adds the keys of a block to it
only when the block differs from the line that the old generation had
at its height (`frozen.dat`): the same block would add each key a second
time, and a block that a reorganisation brought pays keys that the set
lacks. The file goes once the folds pass its last line, and a fold
reads only the lines of its blocks.

**The carried ids.** A client may hold the id of a transaction that the
old generation answered. Until the sync has read the chain again to the
height that the old one had folded, such an id is neither in a record
nor named gone: a block that the sync has not read yet may hold it, and
an answer of gone would make `hw` drop a payment. The file
`carried-ids` keeps them apart from the recent ids; the open of the
store takes them out of the recent ids, where a stop in the middle of
the end leaves them. The file is written also with no id, after an old
generation that answered no transaction: it marks the sync until its
end, which the mode file marks only for the node that the indexer runs.

**The end.** `Wallet.Follow.Course.newSyncEnd` decides it, pure: the
index at the node's best block, at or above the height that the old
generation had folded; the node with every block of its headers, past
its first download; and the node's whole mempool read, where a carried
id may be. The follower looks after each wake and after each read of
the whole mempool, since on a quiet chain no wake follows that read.
Then the carried ids join the recent ids, those that nothing holds are
named gone as after any start, the mode file loses its field `reindex`,
and the log says that the sync has ended. A stop between the first
write and the last leaves a sync that the next start ends. A node whose
chain stays shorter than the old height keeps the sync waiting: the log
says why when the reason changes, and `/health` warns. While it waits,
the log says how far the index has read every 30 seconds, the pace of
the first sync (`Course.syncWaitLine`): on the node of the indexer, which
downloads the chain again, every block wakes the follower, and a line
for each would make some 900,000 lines on mainnet.

**Rejected.** A new index of every account in another folder, the way
out before this one: the user moves the index, the node of the indexer
downloads the chain into a new folder anyway, and the new index has
neither the seen set nor the ids that `hw` holds. A new first sync in
the background, beside the index that answers, with a switch to the new
generation at its end: it would keep the answers of every account for
the time of the sync, hours to days on mainnet, but the sync is rare (a
fork deeper than the journal, blocks that a node of the user's deleted,
an account with a past). Its cost is lasting: a second node that the
indexer pilots beside the first (its start, its watch, its pruning, its
stop, its ports and its folder; a node of the user's with `prune=1`
serves one index only), two indexes on the drive at once, and a switch
that a crash may stop at each point, each with its recovery. A user who
needs answers during the sync runs a second indexer by hand, in another
folder, and points `hw` at it once it has synced (README, "Answers
during a new first sync"). A check of the room before the switch: the
new generation starts with links and empty files, and the old one is
deleted before the node starts, so the drive holds at most the old index
and a few small files.

**Tried.** On regtest, with the node that the indexer runs and a chain of
3,110 blocks (2 GB) that a second node gave it. A kill of the program
with SIGKILL during the download, then a start again: the node had
`-reindex` once. A kill of the node during the download, 10 s after its
start: the program started it again without `-reindex`, and the
follower took it for restarted, checked it again, neither refused it as
of another network nor waited for it for ever, and the sync ended at the
node's best block with the answers of before for 360 addresses, none
refused. On a node of the user's with `prune=1`: the follower waited
with `BlocksGone` in the log and in `/health`, pruned nothing and left
the network on, then ended once the node started again with `-reindex`.
A reorganisation of 400 blocks under a journal of 288 stopped the
follower, and the sync gave the answers of a whole index again. `hw`
saw the same wallet after the sync, on Bitcoin Core with `--node`, on
a pruned node of its own, and on Bitcoin Cash Node.

### Adding an account

**The problem.** An account that a later start names is new to every
layer of the index: the window has no chain of it, and the store none of
its history. Its past in the blocks that the index folded is lost, since
the index keeps no block and its node deletes them. Its past in the tip
layer is not: a start reads the blocks above the store again. Only the
seen set tells which: it holds the key of every address that a folded
block paid, those of the new account among them.

**The question.** Before it, and before the node starts,
`Wallet.Added.addedPast` derives the first window of each chain of each
added account, the 100,000 keys of the lookahead, and looks for them in
the seen set of the live generation. The question
(`Wallet.Mode.Question.addQuestion`) says of each account whether the
index lacks none of its history, and answers it whole, or refuses the
addresses that the folded blocks paid until a new first sync; and then
that `hw` cannot sync a portfolio that holds such an account, since the
refusal of one of its addresses fails the sync of the portfolio, while
the accounts already followed answer as before. Without a terminal and
without `--yes`, the log keeps the question and the start goes on
without the accounts: a program that a service starts again with the
same options must not stop for good on a question.

**The add.** A yes writes the file of the accounts again, the added ones
after the others (`Wallet.Kept.writeKept`, of mode 0600 from its
temporary file on): that write is the commit. `openWallet` then takes
the chains of the file: those that the file `window` names come first,
and the others are added. Their first window is derived from index 0,
as bytes, and `Wallet.Window.addChains` puts them in the table at once,
with no use. A key that a watched address with the same script had has
joined, and enters as those of a growth do (`enterKeys`). The other
keys are new: the open looks for them in the seen set as the bytes of
their chains (`Wallet.Seen.Snapshot.seenAmongBytes`), and a new key that
the seen set holds is unknown, and its address refused. No value of the
heap is made for a key, but for the few that the seen set holds
("Measured", the add). The open writes the unknown keys, the keys of
the new chains, then the window. A stop before the window leaves the
files of the old one, and the next open adds the chains again, to the
same files (`Wallet.AddedSpec`).

**During a new first sync.** The seen set of a new first sync is the one
of the generation before, linked ("A new first sync"), with the keys of
the blocks that the sync read since. A key of an added account that it
holds may come from a block that the sync has read without the account,
whose past is lost for this sync, or from a block that only the
generation before had read, which the sync will read again: the seen
set keeps no height, and cannot tell. Added in place, the account would
be refused at the open, and no read of the sync lifts a refusal: the
user would wait for the whole sync, then need another. So an added
account with a past starts the sync again from its first block, with
every account: the question says so, with what a new first sync costs
on this node (`Question.addSyncRunning`), and a yes writes the next
generation from the live one, as `--new-sync` does. Only the user at the
terminal answers it: `--yes` alone never starts a new first sync, and
`--yes` with `--new-sync` does. An added account without a past is added
in place, since no block that the index read paid it, and the sync
reads the others with it (`Wallet.NewSyncSpec`). A start again costs
the blocks that the sync had read: on a node of the user's that keeps
its blocks, a read of them again; on the node that the indexer runs,
which deletes them, `reindex wanted` again, and the node downloads the
chain again from its first block; on a node of the user's with
`prune=1`, the index waits for the user's `-reindex` once the node lacks
the first block. Rejected: the height of the add kept, with the blocks
below it read again for the account alone. It needs the height at which
each key was paid, which the seen set does not keep, or a second seen
set of the sync's own reads, and the blocks below that height, which the
node that the indexer runs has deleted: more state, and the same
download on that node.

**Rejected.** A refusal of every account that the index does not
follow, the way before: a new index of every account in another folder,
which reads the whole chain again even for an account never used. A
read of the folded blocks again for the added account alone: the node
that the indexer runs has deleted them, and on a node of the user's it
is the read of a new first sync, for one account. A question that stops
a start with no terminal, as the first one does: the index answers
nothing then, also for the accounts that it follows.

## Build order

1. **Read the node's files and scan.** Chain map, block and undo readers,
   scanner, SHA-256. Check the formats against Bitcoin Core 32.1 on
   regtest. Then scan mainnet and compute ids only. This measures the real
   speed and replaces my estimates of counts and sizes. This step is
   complete.
2. **The first build**: all five steps, joined into one run that can stop
   and start again, and the totals checked against the node. The run is
   written and measured on mainnet, and the unspent outputs of its index
   at height 978,084 have the count and the amount that the node gives
   ("Tests", "Totals against the node"). This step is complete.
3. **Answers from the settled files** and the HTTP routes, compared with
   haskoin-store. The answers from the settled files are written,
   checked on regtest against the node and on mainnet against the bytes
   of the blocks, and measured ("The cost of each question"). The routes and the
   program `haskoin-indexer` are written, compared with a real
   haskoin-store on regtest, and measured through HTTP on mainnet ("Through
   HTTP"). This step is complete.
4. **The tip layer**: new blocks, reorganisations, folds, starts and
   crashes, as a library: `Follow` and `Layers`. It is written, checked
   on regtest against indexes built at once, and measured on mainnet
   ("Following the chain"). This step is complete.
5. **The mempool, publishing and health**: the channels to the node, the
   mempool layer joined into every answer, the calls of the follower on
   the node's messages with the folds beside them, `POST /transactions`
   and `/health`. It is written and compared with a real haskoin-store on
   regtest, where `hw` syncs and publishes with the indexer with no
   proxy, and run on mainnet, where `hw` syncs with it ("The mempool and
   the node"). This step is complete.
6. **Join of base and recent**, then Bitcoin Cash. The join is written,
   tested against the first build on regtest, and gives the bytes of the
   first build on mainnet ("Following the chain", "A join of base and
   recent"): it is complete. Of Bitcoin Cash, the facts of its networks
   (`Haskoin.Indexer.Networks`), the readers of the files of Bitcoin Cash
   Node and the refusal of a node of the other chain are written, and
   tested on the files of a regtest node of Bitcoin Cash Node 29.2.0 and
   of a mainnet node (decision 3, edge case 24). The first build, the tip
   layer, its folds and the join take blocks in the order of the ids, as
   the tests on the blocks of that regtest node show (edge case 8). The
   scanner and the answers give an output with tokens the address of its
   locking script and its whole script field (edge case 11). The mempool
   of Bitcoin Cash ("Following a node of Bitcoin Cash") and the networks
   `bch`, `bchtest4` and `bchreg` of the program are written. The indexer
   takes a node of Bitcoin Cash Node that the user runs, or runs one of
   its own (step 7). It was tried on regtest, with tokens in the mempool, at the
   tip, in a reorganisation and after a fold, and on testnet4, where an
   index built up to the node's best block holds the unspent outputs and
   the total amount of `gettxoutsetinfo`.
7. **The node that the indexer runs**: by default the indexer finds or
   downloads `bitcoind`, of Bitcoin Core or of Bitcoin Cash Node, starts
   it, waits for the chain, watches it and stops it. It is written, and
   tried on regtest and on testnet4 of both chains ("The node that the
   indexer runs"). This step is complete. A node of mainnet that the
   indexer runs was not tried.
8. **The table of ids**: the whole id of each settled transaction, by its
   number, then the answers that read it. The table is written: step 2
   writes it, a fold appends to it, the repair of a stopped fold cuts it
   and the index checks its size, tested on regtest and checked on
   mainnet, where it costs 8% of the time of the first build and 48 GB
   ("The table of ids in the build"). The answers that read it are
   written: the history of an address, the ids of a block and the
   spenders of a transaction. They give the same bytes as before on
   regtest, against haskoin-store too, and are measured on mainnet and
   on testnet4 ("The cost of each question", "Against haskoin-store").
   This step is complete.
9. **Wallet mode** ("Wallet mode"). Written: the locks of the folders,
   which serve both modes ("One indexer on a folder"), the mode file, the
   decisions of a start, and the questions. The driving of its node,
   tried on regtest of both programs ("Driving the node"): its arguments,
   its start in C with the death signal, its node file and the id of the
   index, the rules of pruning and of the ceiling, and the kind of a node
   of the user's. The follower of the node takes what it keeps as a
   record of functions ("The mempool and the node"), so that wallet mode
   follows the node with the same code. The wallet index ("The wallet
   index"): the watched window, the tip layer, the wallet store, its
   folds and its journal, checked against the whole index on regtest of
   both programs. Its answers ("The answers of wallet mode"): the routes
   of the whole index, given by a wallet index and its mempool, with the
   refusals and `/health`. Its follower and its mempool ("The follower of
   wallet mode"), checked on regtest nodes of both programs. The program
   runs wallet mode ("The program in wallet mode"), with the node that it
   runs or a node of the user's, and was tried on regtest of both
   programs with `hw`, and on testnet4. A new first sync ("A new
   first sync"), tried on regtest. Adding an account ("Adding an
   account"), tried on regtest of both programs with `hw`, and on
   testnet4. Tried on Bitcoin mainnet with `--node` ("Checked on
   mainnet"); not tried on mainnet: the node that the indexer runs. Not
   to be written: removing an account, and a new first sync in the
   background, beside the index that answers, with a second node ("A new
   first sync", "Rejected").

## Why these choices

- **Why no database.** A database gives a write-ahead log, transactions and
  a sync to disk after each write. An index needs none of them, because it
  can be computed again from the chain. LMDB and RocksDB are also at their
  slowest on the work of a first build: billions of keys inserted in random
  order.
- **Why not one file for each address.** There would be over a billion
  files. The file system would spend more on its own tables than any
  database does.
- **Why the address key has 12 bytes and the transaction id only 8.** The
  record of an address holds its amounts, and nothing checks them at read
  time. So the key itself must make a collision practically impossible:
  with 8 bytes, there is about a 6% chance that two addresses of the chain
  share a key. A transaction is read and checked against its full id
  anyway, so 8 bytes are enough there.
- **Why an unspent output is not checked against its transaction.**
  Since 2026-12-05 an unspent output comes from the record of its
  address, the table of ids and `txs.dat`, and its script is the one
  that haskoin-core makes of the address asked. On the Bitcoin networks
  that is, byte for byte, the script of every output whose key is the
  key of the address: haskoin-core gives an address to one form of each
  kind of script, with the shortest pushes, and no address, so no key,
  to the same form with longer pushes. The check of each output against
  its transaction, which read the transaction from the node's files,
  compared the same 12 bytes of the key, so it could not see two scripts
  of one key either. Such a pair takes about 2^48 attempts to someone
  who chooses both scripts. The balance of the key is then the sum of
  both, before and since. The unspent outputs of the second script came
  with their own script and address, and now come with those of the
  address asked. `hw` keeps only the coins of its own addresses, and
  refuses an answer in which a coin has another script than its
  transaction pays: before, it dropped those coins; now, it refuses the
  answer. Its addresses are of one key of its own, so a pair with one of
  them takes 2^96 attempts. A guard would carry more bytes of the
  SHA-256 for each output in the address file.
- **Why the spenders need a step of their own.** The undo data gives the
  script and the amount of a spent output, but not the number of the
  transaction that made it. Only the join of step 3 gives that number.
- **Why the tip has no file.** It is a value in memory that is computed
  again from the node's files. So there is no undo log to keep correct.
- **Why a group of undo entries has a CRC, and a file of its own.** The
  checksum of an undo record covers the whole undo data of its block: a
  full transaction that reads only its entry cannot check it. The first
  build proves the checksum of each record, and the scanner computes the
  CRC-32C of each group of bytes that it proved, as it steps over them:
  a question finds with the CRC a byte of the node's files that changed
  since, as after a reindex or on a damaged drive. A CRC of 32 bits finds
  every change of 32 bits in a row or fewer, and misses a random change
  once in four billion; it is no defence against someone who writes the
  node's files, and neither is the index, which the same user writes. The
  CRC-32C has an instruction on x86-64 processors since 2008 (SSE 4.2),
  which the program chooses when it runs, with no option of the compiler
  for the processor that builds it, and a table in plain C elsewhere.
  The groups have a file of their own, not 8 more bytes in each record
  of `txs.dat`: a record for each group of K entries is K times smaller
  than one for each transaction, `txs.dat` keeps its format and its
  bytes, and the tip layer keeps the groups of its blocks for the fold.
- **Why the whole id of each transaction, against principle 4.** The
  index found an id from a number by reading the transaction from the
  node's block file and hashing it. The comparison with haskoin-store
  ("Against haskoin-store") showed three answers slower for that
  reason: a page of 200,000 transactions of an address (1.2 s against
  0.23 s on 4 cores), the ids of a block of 12,475 transactions (5.8 ms
  against 1.7 ms), and the spenders of a transaction with many spent
  outputs (52 ms against 13 ms). The table of ids gives an id with one
  read of 32 bytes, and the ids of a block or of a page of history with
  one read of records next to each other. On mainnet, on 4 cores, the
  page now takes 76 ms against 1.16 s before, the ids of the largest
  block 1.3 ms against 3.3 ms, and a payout with 1,298 spenders 12.5 ms
  against 51 ms ("The cost of each question"). Its price is 48 GB of drive on
  mainnet, half of the index before it. The scanner computes every id
  anyway, so step 2 writes the table with no more work of the
  processor. The build keeps `txids.dat`, the first 8 bytes of each id,
  for steps 3 and 5: they read 12 GB of it, where the starts in the
  table would be 48 GB, and step 5 reads its file two to six times; it
  costs 12 GB of writes in step 2 and of room until step 5.
- **Why the table of ids has no checksum.** The records of the index
  are trusted as the indexer wrote them, as are the history numbers of
  the address file: a record of the table that the drive damaged gives
  a wrong id, as a damaged history gives a wrong transaction. A check of
  an id against its transaction costs the read and the hash that the
  table saves, and a checksum of the records would guard the table
  against a damage that no other file of the index is guarded against.
  The checks are on the node's files instead: the
  merkle root, the checksum of the undo records and the CRC of the
  groups, because another program writes them, and writes them again at
  a reindex.
- **Why the file of spenders holds the index of the input.** A full
  transaction gives, for each spent output, the id of the spender and
  the index of its input that spends the output. Until 2026-12-05
  `spenders.dat` held the number of the spender alone, and an answer
  read the record of each spender in `txs.dat` and its bytes in the
  node's block file, and walked its inputs to the one that spends the
  output: on mainnet, with the files in memory, 14 µs of the 42 µs of a
  whole answer of a recent transaction, and 26 of 59 at random heights;
  79 to 135 µs of 404 to 536 µs with the pages dropped. The index costs
  2 bytes a record, 6 in place of 4: 8.1 GB on mainnet. 2 bytes hold any
  index: the largest count of inputs of one transaction of mainnet is
  20,000, to height 978,084, and Bitcoin Core refuses a block whose
  bytes without the witnesses pass 1,000,000 (`bad-blk-length`), where
  an input has 41 such bytes at least: 24,390 inputs at most. 1 byte,
  with the walk for an index past it, would leave the walk to 244
  million spends, 6.8% of those of mainnet, and to 14.9% of those of
  testnet4; 4 bytes would cost 16.2 GB, and a file of its own a second
  read. An answer no longer checks that an input of the spender spends
  the output, as it reads nothing of the spender. The index comes from
  the scanner, which reads it in the bytes of a block that its merkle
  root proves, in the first build and in a fold alike, and step 3 of the
  first build checks that each spend names an output of the chain that
  nothing else spends. A record that the drive damaged gives a wrong
  spender, as a damaged history gives a wrong transaction (the decision
  above).
- **Why the runtime keeps its default options, all but the slice.** On
  2026-12-01 the options of the collector that the GHC user guide
  suggests were measured against the defaults on mainnet, on 24 cores
  and inside 4 cores and 8 GB, with the benches of the join, the fold,
  the start and the answers (two runs each, four for the defaults of the
  answers):

| Measure | Default | `-AL256m` | `-A64m -n4m` | `-qn4` | `-qg` |
|---|---|---|---|---|---|
| A join of 1.54 GB of recent files, 24 cores | 111 and 130 s | 117 and 118 s | 105 and 109 s | 95 and 102 s | 97 and 99 s |
| A fold of 144 blocks, 24 cores | 35 and 37 s | 37 and 37 s | | 23 and 25 s | 22 and 23 s |
| A fold of 144 blocks, 4 cores | 21 and 22 s | 21 and 23 s | | the default | |
| The start of `bench/Follow.hs`, 24 cores | 12.0 and 12.2 s | 11.5 and 11.5 s | | 10.7 and 10.8 s | 10.7 and 10.8 s |
| 1,000 transactions whole, by 100, 24 cores | 147 to 182 ms | 160 and 163 ms | 179 and 181 ms | 266 and 283 ms | 307 and 308 ms |
| 1,000 transactions whole, by 100, 4 cores | 234 and 335 ms | 232 and 236 ms | 301 and 303 ms | the default | 308 and 309 ms |

A larger limit of large objects (`-AL`) changed nothing but the start, by
0.6 s. A larger allocation area cut the collections of a join from 71,000
to 2,000, but the join held 5.2 GB in place of 2.8, and the questions
slowed inside 4 cores. These joins decoded the records of both files
whole: the join of today makes 19,000 collections with the defaults, and
its collector takes 10 s of the run in place of 32 ("A join of base and
recent" above), and these folds wrote the recent files record by
record: a fold of today allocates 118 GB in place of 182 ("Measured"
of "Following the chain"). Fewer threads of collection (`-qn4`), or one
(`-qg`), made the folds, the joins and the start faster on 24 cores,
where each collection stops 24 threads: a run of the bench that folds
spent 13.7 s in the collector on 24 cores, and 5.6 to 5.8 s on 4. But
they slowed the question that reads 100 transactions at once, which runs
on many cores, by 65 to 90%. The server answers, folds and joins on 4
cores by default (`--cores`), where `-qn4` is what the runtime does
anyway, and `-qg` is slower: so the defaults stay. A server that is given
many cores, and whose folds matter more than its reads of many
transactions, can take `+RTS -qn4`.

On 2026-12-05 the size of the stack chunks (`-kc`, 32 KiB by
default), a larger allocation area (`-A`, 4 MiB a core by default),
two threads of collection (`-qn2`) and the non-moving collector
(`-xn`) were measured too: on a server of testnet4 inside 4 cores and
8 GB, 8 connections for 10 s on each question, two runs of the
defaults; and on mainnet with the throwaway program of "Against
haskoin-store" (the index, a tip layer of 100 blocks, a mempool of
32,256 transactions), 8 threads that asked 100 whole transactions for
30 s with the collection every 10 seconds, through the library of the
day, which reads each transaction in a thread of its own, then one by
one in each thread, with no fork:

| Answers a second | Default | `-kc4k` | `-A16m` | `-qn2` | `-xn` |
|---|---|---|---|---|---|
| testnet4, the sync of a wallet | 1,949 and 1,937 | 1,967 | 1,809 | 1,755 | 1,783 |
| testnet4, 100 transactions whole | 422 and 422 | 461 | 464 | 381 | 398 |
| testnet4, one transaction whole | 30,957 and 30,602 | 31,798 | 31,328 | 30,895 | 29,556 |
| testnet4, `/health` | 258,575 and 260,774 | 259,206 | 214,532 | 234,054 | 251,113 |
| testnet4, the transactions of an address | 25,320 and 25,100 | 25,140 | 21,383 | 24,750 | 24,724 |
| testnet4, the balances of 100 addresses | 2,291 and 2,295 | 2,301 | 1,940 | 2,241 | 2,185 |
| testnet4, resident memory | 183 to 226 MiB | 168 to 209 MiB | 245 to 287 MiB | 183 to 191 MiB | 210 to 252 MiB |
| mainnet, 100 transactions, a thread for each | 541 to 549 | 651 and 654 | 653 and 657 | 445 | 527 |
| mainnet, 100 transactions, one by one | 1,068 and 1,069 | 1,022 | 1,017 | 1,024 | |

A smaller chunk of stack gains only where a thread is forked for each
transaction: such a thread outgrows its first stack of 1 KiB and takes a
chunk of 32 KiB. With `-kc4k`, one transaction whole allocated 227 KB in
place of 312, and 100 transactions 20 MB in place of 27; but `/health`,
whose answer forks nothing, allocated the same 64.8 KB, so that Warp's
own threads gain nothing, and the transactions read one by one were 4 %
slower. A larger allocation area gains on the same threads, but slowed
`/health`, the transactions of an address and the balances by 15 to 18 %
on testnet4, the sync of a wallet by 7 %, and the transactions read one
by one by 5 % on mainnet (`-A8m`: 1,052); it also costs its size on each
core that the runtime starts with: a server started on 24 cores (`+RTS
-N24`, as the program does on such a machine) held 313 MiB with `-A16m`
in place of 184. Two threads of collection and the non-moving collector
were slower or the same everywhere, and the second holds more memory
("Against haskoin-store"). A smaller growth of the old generation
(`-F1.5`) held 1,018 MiB on mainnet in place of 1,286, for 1.5 % fewer
answers, but made twice as many major collections, whose cost grows with
the mempool. So the defaults stay: what the forks of the transactions
cost is for the code to remove. Neither `-n` (chunks of a large
allocation area) nor `-I` (the collection after 0.3 s without work,
which frees Warp's blocks after a burst) was measured.

Since 2026-12-06 the program runs with a time slice of 1 ms, in place
of GHC's 20 ms: `package.yaml` links it with `-N -C0.001`. The
maintainer chose it after the measures below. A thread runs for a slice
before the next thread of its core. Only `-C` counts: the runtime ticks
as often as the slice needs it, and `-V0.001` alone, ticks of 1 ms with a
slice of 20, changed nothing. Beside pages of 200,000 items, a light
request waits for the slice of a thread of a page to end ("A huge
question on a thread of its own" has the table), and the slice of 1 ms
cut the 99th percentile of such requests to about a third. Over HTTP it
cost nothing measurable elsewhere, and the first build of mainnet took
no longer with it than the drift of the drive from one build to the
next; an idle server wakes more often. `+RTS -C0.02 -RTS` gives a
user GHC's slice back. The benchmarks are linked with the slice of the
program, so that they measure what the program does: a measure made
before 2026-12-06 ran with 20 ms, and a run with `+RTS -C0.02` compares
with it.

The slice was first measured on d7b3b10, on 2026-12-05. With a slice of
1 ms (`+RTS -C0.001`), beside 4 clients that ask pages of
transactions, the light requests had a median of 1.74 ms and a 99th
percentile of 11.9 ms, against 5.39 and 34.5 (3.85 and 27.9 with a huge
question on its own thread); in the mix, 1.1 to 1.3 and 12 to 13 ms
against 3.2 to 4.4 and 32 to 43.

On d7b3b10, in turn A B B A against the same code with GHC's slice, the
slice of 1 ms cost the questions that run on several threads at once
with several clients: each core goes through the scheduler of the
runtime 1,000 times a second, and the threads of its requests take turns
more often. The balances of 100 addresses gave 2,732 to 2,746 answers a
second instead of 2,840 to 2,848 with 4 clients (3.7 % fewer), 1.9 %
fewer with 16 and 1.7 % with 64, for 2 to 3 % more processor time an
answer; one transaction with 64 clients 1.4 % fewer (99th percentile 3.3
ms against 2.9); `/health` 0.5 to 1 % fewer with 16 and 64. Ticks of 1
ms without the slice cost nothing. With 1 client, one transaction gave
14,709 to 14,829 answers a second against 14,589 to 14,614, both with a
median of 58 µs, and the sync 3 % more. The sync with 4 to 64 clients,
100 transactions, and a page of 200,000 alone did not change beyond the
noise. A slice of 5 ms halves both the gain and the cost: the balances
of 100 addresses 1.0 to 1.8 % fewer, one transaction with 64 clients 0.8
% fewer. Idle, the server woke 70 times a second instead of 15 (4,197
switches of its threads in 60 s, against 918), for 50 ms of processor in
60 s against 40: the runtime stops its ticks once the program is idle,
and starts them again at each request or block. The first build of
testnet4 inside 4 cores took 10.7 to 12.7 s against 9.4 to 11.2 s, in
turn A B B A twice: its first step, which reads the blocks on every
core, 5.8 to 6.4 s against 5.0 to 6.8, so up to a tenth more, near the
noise of the machine.

On 2026-12-06 the final benchmark against haskoin-store measured the
slice again on 2bdc53d, over HTTP on testnet4 inside 4 cores and 8 GB:
the same server, started a second time with `+RTS -C0.001`, ran in turn
with the one with GHC's slice. On five light questions with 16 and 64
clients (`/health`, the best block with 10 heights, one full
transaction, the balances of one address, the history of an address),
the slice moved the answers a second by −1.0 to +2.5 %, the 99th
percentile by −0.33 to +0.11 ms, and the processor time of an answer by
2 % at most: within the spread of two runs. The balances of 100
addresses gave 1 to 4 % more answers a second with it, from 1 to 128
clients (3,382 against 3,302 with 4), with a 99th percentile lower by
0.02 to 1.0 ms, where d7b3b10 had lost 1.7 to 3.7 %; the server with
the slice had just started, the other had served for 3.4 hours. Among
light requests at 12,606 a second on 64 connections, beside 2 or 8
clients that asked pages of 200,000 transactions, the 99th percentile
of the light requests was 7.1 and 8.1 ms against 25.2 and 26.1, their
median 0.94 and 1.09 ms against 0.89 and 0.78, for 23.9 and 24.7 pages
a second against 24.1 and 25.2 (2 % fewer with 8 clients). In the
benchmark `answers` on mainnet, whose clients are threads of the
benchmark (the mode `gate`, 64 clients that ask one transaction each,
warm, inside 4 cores and 8 GB), the slice cut the 99th percentile to 15
to 18 ms in 3 runs of 4, 48 in the other, against 48 to 77 ms in 5 runs
of 6, 0.57 in the other, and the answers a second by 14 % (a median of
13,886 against 16,144). Such a client never stops on a read from
memory, so it holds its core until its slice ends. Over HTTP the thread
of a connection stops after each answer: one transaction with 64
clients had a 99th percentile of 1.12 ms, and 1.23 with the slice.

On 2026-12-06 the first build of mainnet was timed with both slices:
the benchmark `first-build` of 40249c2, one binary, on 24 cores with a
budget of 30 GB, to height 978,084, with the node's files dropped from
the cache before each build; A with GHC's slice, B with `+RTS -C0.001`.
Each build wrote an index of 151.7 GB, the same size each time, took
337.3 to 337.8 GB of the drive at its peak, and held 20.1 to 22.8 GB of
memory at most, in step 5. The drive got slower from one build to the
next, whatever the slice, so the builds ran in turn, A B B A, in two
series (seconds):

| Build | Slice | Whole | Map | Step 2 | Step 3 | Step 5 | Step 4 | User and system time of the processors |
|---|---|---|---|---|---|---|---|---|
| 1 | 20 ms | 475.2 | 3.8 | 325.9 | 54.0 | 19.2 | 69.0 | 2,295 and 609 |
| 2 | 1 ms | 586.8 | 3.9 | 430.1 | 50.4 | 17.3 | 82.0 | 2,231 and 541 |
| 3 | 1 ms | 679.7 | 3.8 | 494.7 | 54.8 | 20.8 | 102.1 | 2,230 and 572 |
| 4 | 20 ms | 745.2 | 3.9 | 579.9 | 48.7 | 17.0 | 92.3 | 2,195 and 499 |
| 5 | 20 ms | 660.5 | 3.9 | 493.7 | 54.3 | 20.5 | 85.0 | 2,226 and 464 |
| 6 | 1 ms | 658.1 | 3.8 | 437.6 | 56.4 | 29.9 | 126.9 | 2,241 and 496 |
| 7 | 1 ms | 683.7 | 3.8 | 512.5 | 55.2 | 17.9 | 90.9 | 2,237 and 502 |
| 8 | 20 ms | 777.1 | 3.8 | 566.4 | 57.6 | 22.9 | 123.0 | 2,206 and 495 |

The first series ran back to back. The second started each build once
the drive was back at 40 °C, 3 to 4 minutes after the build before: each
time the drive was at 80 °C within 2.5 minutes, near its warning limit
of 82 °C, and the builds still got slower one after the other. What grew
was the time that the threads waited for the drive: in step 2, 5,063 to
8,157 seconds summed over the threads for the reads, and 3,314 to 8,437
for the writes. What the threads computed took the same time whatever
the slice: in step 2 the scan 982 to 1,077 seconds summed over the
threads, in step 3 the join 395 to 468, in step 4 the sort 454 to 475.
In turn A B B A, the builds with the slice of 1 ms took 3.8 % longer in
the first series and 6.7 % less in the second, and in each pair of an A
and a B side by side, the B took from 12 % less to 23.5 % more. So the
slice cost the first build nothing that these builds can tell apart from
the drift of the drive, which took the same build from 475 to 777
seconds in less than two hours.

## Decisions for you

1. **The interface. Made on 2026-11-30: the one of haskoin-store.** The
   same routes, parameters, JSON, errors and status codes as haskoin-store,
   for the 11 routes above, so that `hw` needs no change.
   `Haskoin.Indexer.Web.Routes` follows the router of haskoin-store step
   by step. The large answers are written by `Haskoin.Indexer.Web.Json`
   in the bytes of the encoders of haskoin-store-data, which a property
   of the tests compares on generated values of every network, in a
   fraction of their time ("Through HTTP"); the small ones use those
   encoders. The alternative was a new binary interface, which is faster
   to encode but needs a second client in `hw`.

   The library keeps haskoin-store-data. It still takes from it the
   records of the answers, which the readers of the files, the layers
   and the routes share, the fee and the replacement flag of a
   transaction (`toTransactionWithId`), the parsing of the parameters,
   the errors with their messages, and the report of `/health`: 30 names
   in 10 modules. Without it, the program would build 39 packages fewer
   (146 instead of 185), lens, wreq, tls and http-client-tls among them,
   but the tests would still need it as the reference of the bytes, and
   the indexer would keep its own copy of these parts, whose bytes must
   stay those of haskoin-store, for no gain of speed.
2. **The dependency on the node's undo files. Made on 2026-12-01: Bitcoin
   Core 32.1, and a warning for any other node.** The undo files make the
   first build parallel. Their format, and those of the block files and
   `xor.dat`, are internal to Bitcoin Core and can change with a release.
   The indexer is checked against Bitcoin Core 32.1 only: the readers are
   tested on files that 32.1.0 wrote, and the trial on testnet4 ran on
   32.1.0. The README guarantees that release and no other. Two versions
   are the same release when their major and minor numbers are: 32.1.0 and
   32.1.1 are 32.1. The indexer asks the node its version
   (`getnetworkinfo`) at its start and every 10 seconds while it serves,
   and writes one line when the node is another release or another client
   than Bitcoin Core, once for each version that the node gives
   (`Haskoin.Indexer.Node.Version`). It goes on: another release may keep
   the formats, and the checksum of each undo record and the checks of the
   readers would stop it on most changes. A refusal would stop a user who
   upgrades the node before the indexer is checked against the new
   release. To support a new release: run the checks of
   `test/data/regtest/README.md` on a node of that release, then change
   the checked release of `bitcoinCore` in `Haskoin.Indexer.Networks` and
   the README together, with the archives of the release and their
   SHA-256 in `Haskoin.Indexer.Managed.Release`, which the indexer
   downloads. Bitcoin Cash Node is checked against 29.2 in the
   same way (`test/data/bch-regtest/README.md`, `bitcoinCashNode`), and a
   node of the other chain is refused (edge cases 24 and 26). While the indexer
   serves, the version that the node gives is compared with the program
   of the network. The alternative to the undo
   files, all unspent outputs in memory, works with any node but reads the
   blocks one after the other: hours, not minutes.
3. **Bitcoin first.** Bitcoin Cash Node writes the block and undo files of
   Bitcoin Core, with no `xor.dat`: the readers read them with no
   unmasking, and compare each record with the magic bytes of the files
   of the network (`Haskoin.Indexer.Networks`), which are not those of
   its messages. Its undo data keeps a coin with a token, and a P2SH32
   script, whole (`test/data/bch-regtest/README.md`). On a mainnet node of
   Bitcoin Cash Node 29.2.0 at height 980,542, the map found every block
   linked to the first one, no stale block, no strange end of a file, and
   the best block of the node. Every undo record of the main chain
   decoded: 1,031,323,344 spent outputs, none refused, 11,546,207 of them
   with a token. The scan with the kernels read the 218 GB of blocks and
   the 30 GB of undo data in 43 s, 5.0 GB/s, with no failed block. The
   scanner gives an output with a token the address of its locking script
   (edge case 11). It has no `sequence` channel: the indexer follows its
   mempool by its hints and by comparisons with the whole mempool of the
   node ("Following a node of Bitcoin Cash").
   The first build of that node at height 980,550 (2026-12-06, 24 cores,
   a budget of 34 GB) took 137 seconds on a drive trimmed that day: the
   map 4.1, step 2 87, step 3 20, step 5 4.3 and step 4 20. It held 13.3
   GB at most, in step 2. Before the trim, the same build took 268
   seconds, step 2 184 of them, and 113.3 GB of the drive at its peak,
   with its temporary files kept to the end. The two builds, the second
   with the final code of the Bitcoin Cash work, gave the same bytes. The
   index is 41.0 GB, for 418,487,947 transactions,
   1,156,696,240 outputs and 368,626,339 address keys. Its unspent
   outputs are those of `gettxoutsetinfo` at that block, 58,784,019
   outputs for 20,126,444.32740003 coins (`bench/check/totals_check.c
   --cash`), of which 908,523 hold tokens; 12,454,983 funding records
   have the mark of the tokens. The unspent outputs of 267 addresses paid
   in its last 60 blocks, 1,325 outputs of which 502 hold tokens, are
   those of `scantxoutset`, script fields and tokens included, and 300 of
   their transactions in full, 5,790 outputs and 2,801 inputs, those of
   `getrawtransaction`.
4. **Answers that differ from haskoin-store.** Step 3 found these, in
   `Haskoin.Indexer.Answers`:
   - The indexer returns only blocks of the main chain at a height.
     haskoin-store also returns the blocks of other branches that it saw.
     `hw` keeps only the main chain.
   - It never returns a deleted transaction. `hw` treats a missing
     transaction as a dead one.
   - The two pairs of coinbases with the same id (edge case 6): an id
     gives the later one, as in haskoin-store. haskoin-store also moves
     the earlier one to the later block, so the transactions of the
     earlier block give the later transaction there. The indexer gives
     each in its own block. `hw` asks the transactions of its own
     addresses, and these four pay to a public key, which has no address.

   The routes were then compared with a real haskoin-store
   (`bench/check/store_compare.py`): haskoin-store 2.0.0 of the image of
   the regtest of haskoin-wallet, built from its commit f46f35ab, on a
   regtest chain of 287 blocks with every kind of output, a busy address,
   a transaction of 300 outputs, one of 300 inputs, times that go back,
   and a reorganisation that left a stale block and a deleted
   transaction. Both servers follow the chain while the script makes it:
   the first build of the indexer takes blocks 0 to 23, the program
   serves from block 123 on, folds blocks 24 to 167 into its files, and
   sees the stale block leave the chain. At the same best block, both
   servers got 56,035 requests: every route, method and error, forms, and
   a grid of limits, offsets and starts on 8 addresses. 51,188 answers are
   the same bytes, with the same status and type, as when the indexer
   served one first build of the whole chain. The 4,847 others have three
   causes, which the script counts apart:
   - **A block of another branch** (93 answers), the first item above.
     `/block/heights` also gives the stale block at its height.
     `/transactions/block/HASH` of a stale block is `[]` in haskoin-store
     and 404 in the indexer. A list that starts at the hash of a stale
     block starts at its height in haskoin-store, and at its newest item
     in the indexer, as for any hash it does not know.
   - **A number of 2^32 or more** (4,753 answers). haskoin-store cuts
     `offset` and `heights` to 32 bits before it checks them: an offset
     of 2^32 is 0, and a height of 2^32 is block 0. The indexer refuses
     that offset as above 50,000, and has no block at that height. A
     limit of 2^32 gives the most items in both.
   - **The page of the reference of the API**, `GET /` (1 answer). The
     indexer serves only the routes that `hw` asks: the other routes of
     haskoin-store are 404.

   Two defects that the comparison found are fixed: `POST /transactions`
   was read as a list of ids, and an unknown parameter of `/block/heights`
   did not name `heights` as haskoin-store does.

   The comparison then makes unconfirmed transactions in three stages,
   with the node's ZeroMQ channel and RPC given to both servers: a chain
   of three, a replacement by fee, a transaction that the next block
   confirms, one that a conflict in that block removes, and one that a
   reorganisation returns to the mempool. At each stage it waits until
   both servers agree with the node on each transaction, and asks both
   every route of these transactions and their addresses, with the grid of
   limits, offsets and starts, `/health`, and in the first stage `POST
   /transactions` of a transaction that the node takes, one with no fee,
   one that spends an output that a block spent, one in conflict with a
   smaller fee, and one in the mempool already. In the last run, the
   5,274 requests of the three stages gave 441 differences, none new, of
   three causes:
   - **The second that a transaction entered the mempool** (437 answers).
     The indexer gives the node's time (`getmempoolentry`), haskoin-store
     its own clock when it heard of the transaction. The script spaces
     the transactions 8 s apart, so the order is the same, and compares
     the answers without these seconds: they are then the same.
   - **The facts of `/health` that each server has of its own** (3
     answers): the version, the time, the ages, the database and Redis of
     haskoin-store, the sources of a whole mempool, the warnings. The
     status, the checks and their limits are the same.
   - **A transaction that haskoin-store refuses before the node does**
     (1 answer): both answer 400, haskoin-store with the words of its own
     checks, the indexer with the node's reason, `A node refused the
     transaction: REASON`. The indexer does not check a transaction
     itself: the node does, and says why.

   The run before it found one defect, now fixed: after the
   reorganisation, `/health` gave a best header 2 below its best block,
   the node's header of 10 s before.

   haskoin-store keeps a transaction that left the mempool without a
   block, marked deleted, and the indexer forgets it. Both answered the
   same for each such transaction of the stages; the script counts the
   case apart should they differ.

   `hw` then used the indexer with no proxy. On regtest, beside the
   comparison, a throwaway wallet synced, saw a payment unconfirmed and
   then confirmed, and sent a payment, which the indexer gave to the node
   and `hw` saw unconfirmed, then confirmed after the next block. On
   mainnet, the wallet of the public test mnemonic of BIP 39 synced at
   block 978,231 from the indexer inside 4 cores and 8 GB: 413
   transactions on 89 addresses, in 0.9 s with the start of its
   container. On testnet4, a wallet with test coins synced, published two
   payments to itself, the second on the unconfirmed change of the first,
   saw both unconfirmed and then confirmed, and sent every coin back
   ("The trial on testnet4").

   On 2026-12-06 the image held haskoin-store 2.1.0. With it, the run on
   Bitcoin gave the same 56,035 requests and 4,847 differences, and its
   stages 5,274 requests and 311 differences, none new.

   **On Bitcoin Cash** (`--chain bch`), haskoin-store 2.1.0 and the
   indexer followed a regtest Bitcoin Cash Node 29.2.0 while it made the
   chain of the test data of Bitcoin Cash: tokens of every kind on each
   kind of script, blocks whose transactions spend a later transaction of
   the same block, stale blocks and blocks out of order. With the cases in
   the tip layer of the indexer, at block 131, both servers got 57,874
   requests, each address also in every form that haskoin-store reads or
   refuses; at block 280, once the indexer had folded the cases into its
   files, 58,037. In both, 7,425 answers differ, by the causes above:
   1,087 from blocks of other branches, which the cases hold more of,
   6,337 from numbers of 2^32 or more, and 1 from the page of the
   reference. The five stages of unconfirmed transactions with tokens
   (the head of the script) gave 8,229 requests and 820 differences, none
   new: 416 from the second that a transaction entered the mempool, 7 from
   the facts of `/health`, 2 from transactions that haskoin-store refuses
   before the node does, and one cause of Bitcoin Cash.
   - **A transaction that left the node's mempool with no message** (395
     answers): the node evicted it from its full mempool, or let it
     expire. haskoin-store keeps it unconfirmed, and the indexer forgets
     it ("Following a node of Bitcoin Cash"). In these two stages, the
     script also checks that the indexer gives the unspent outputs and
     balances of the node's `scantxoutset` for the addresses concerned.

   `bench/check/hw_trial.py` then ran `hw` against both servers, on each
   chain. A throwaway wallet synced on the indexer alone, received a
   payment, unconfirmed then confirmed, sent one through the indexer and
   saw its change, and followed a reorganisation that took the payment out
   of its block and then put it in a block of the new branch. On Bitcoin
   Cash, it received an output with fungible tokens: it named the coin as
   one that holds tokens, locked it, refused to spend it, and left it out
   of a payment of all its coins. The same wallet then synced on
   haskoin-store, and gave the same balance, transactions and coins.

   What the comparison does not ask differs by design:
   - A request names at most 200,000 addresses or heights, and 5,000 ids
     of transactions or heights of full blocks; more is refused with 400.
     A form is read up to 80 bytes for each item that it may name, 16 MB;
     more is refused with 413. haskoin-store bounds neither, and reads a
     form of a million addresses whole.
   - No headers for the pages of other sites. Compression with gzip
     only for a client of another machine that asks for it, and only of
     the answers of 1 KiB or more; a client on the loopback gets every
     answer plain. haskoin-store compresses every answer for every
     client that asks ("Compression with gzip, since 2026-12-05").
5. **A reorganisation deeper than 100 blocks rebuilds the index.** The
   alternative is code that takes blocks out of the settled files. I would
   not write it for a case that costs 30 minutes and has never happened on
   mainnet. The follower refuses such a chain with `DeepReorganisation`.
   The program then stops with a message that says to build the index
   again, and does not delete the index by itself.
6. **The command and its options. Made on 2026-11-30: a few conventional
   ones, which can change later.** One program, `haskoin-indexer`, with
   `--net`, `--node`, `--dir`, `--temp`, `--host`, `--port`,
   `--build-memory`, `--build-cores`, `--cores`, `--node-rpc`,
   `--block-timeout` and `--tx-timeout`; the README lists them with their
   defaults. The node needs `zmqpubsequence` in its `bitcoin.conf`, and the
   indexer reads its cookie file: no option names the channel, which the
   node gives by RPC. The first start builds the index and says how far
   it is; each start then opens it, and follows the node. SIGINT and
   SIGTERM stop it. **Changed on 2026-12-04**: `--node` has no default
   any more, and names a node that the user runs; without it the
   indexer runs its own node (decision 9), with `--node-data` for its
   folder and `--bitcoind` for its program. `--node-rpc` goes with
   `--node` only.
7. **The channels to the node. Made on 2026-11-30: a copy.** haskoin-store
   has a ZeroMQ subscriber and an RPC client (`NodeZmq.hs`,
   `NodeRpc.hs`). The indexer copies what it needs, in `Node.Zmq` and
   `Node.Rpc`: about 250 and 370 lines. A small library shared by both
   would tie the releases of the two packages, for code that changes only
   with the protocols of ZeroMQ and of Bitcoin Core.
8. **The cores of the runtime and the questions at once.** A question
   runs its reads 32 at a time, and nothing bounds the reads of all
   questions together ("The cost of each question"). So the server must
   bound the questions that it answers at once, and choose the cores of
   the runtime: a block of 5,000 transactions took 30 to 50 ms with 4
   cores and up to 180 ms with 24. haskoin-store also bounds each list
   (`WebLimits`), and the answers give all for a limit of 0, as the
   library of haskoin-store does, so the routes must apply the same
   bounds. **Made on 2026-11-30: reasonable limits, which can change
   later.** `defaultLimits` of `Haskoin.Indexer.Web.Limits` holds them:
   - 4 cores by default; `--cores` gives more, never more than the
     machine has.
   - 100 questions at once. A question keeps its turn until its answer
     is encoded; one that finds no turn within a second gets 429, as
     from a full haskoin-store.
   - The defaults of haskoin-store 2.0.0, as its `--help` gives them:
     200,000 items, 5,000 full transactions, an offset of 50,000 at most,
     and 100 items when no limit is given.

   In a scope of 4 cores and 8 GB, 100 requests at once for the
   transactions of a block of 6,083 took 3.5 s each, and 200 at once
   gave 129 answers in 5.7 s and 71 refusals after 1.4 s. The server
   then held 4.6 GB, and still held it after minutes without a request;
   the next questions brought it down to 1.4 GB ("Through HTTP"). A
   smaller count of questions at once would bound that memory, at the
   price of more refusals.
9. **The node. Made on 2026-12-04: the indexer runs it by default.**
   Without `--node`, the indexer runs a `bitcoind` of its own, in the
   folder `node` of its index, with no connection from outside, and
   stops it when it stops. It takes the `bitcoind` of the machine, or
   asks, downloads Bitcoin Core 32.1, or Bitcoin Cash Node 29.2.0 on
   Bitcoin Cash (since 2026-12-07), and checks the SHA-256 that its
   source holds; the README gives the steps to check that hash against
   the signatures of the release. When a node of the network has its files
   in `~/.bitcoin`, or the `PATH` has a `bitcoind`, and no option chose,
   it asks before it starts a second one. `--node DIR` keeps the way of
   before: a node that the user runs. "The node that the indexer runs"
   gives the design, what was rejected, and what was tried.
10. **The confinement of the node. Made on 2026-12-08: Landlock and a
    filter of Unix sockets, applied by the indexer.** No container. The
    indexer confines every node that it starts, in both modes, the
    starts of the watch too; on a kernel without Landlock, the node
    starts as before, with a line ("The confinement"). Proposed, not
    decided yet:
    - A system that has Landlock and refuses a later step stops the
      start, with the step and `--node`. The alternative: start
      unconfined with the warning of a system without Landlock, which
      never stops a user, but lets a defect of the rule pass unseen.
    - The lines: one on the standard output for a confined node, with
      the ABI, and a warning on the standard error for one that is not.
      The alternative: a line only when the node is not confined.
    - No option to turn the confinement off. The alternative: an option
      for a user whose `bitcoin.conf` needs a file or a Unix socket
      outside the folder, who can also run the node and give `--node`.
11. **A new first sync beside the index. Made on 2026-12-10: not
    built.** A new first sync of wallet mode runs in the folder of the
    index, with its one node, and the index does not answer until it
    ends. The indexer never runs a second node. A sync in the background
    would keep the answers of every account during a rare sync, at the
    lasting cost of a second node to pilot, two indexes on the drive,
    and a switch with a recovery at each point ("A new first sync in
    place", "Rejected"). A user who needs answers during the sync runs a
    second indexer by hand (README, "Answers during a new first sync").
