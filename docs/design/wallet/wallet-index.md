# The wallet index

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

## The watched window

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
multiplication: a window of 3 accounts took 24.0 MB with it and 16.8 MB
without, and a miss 17 ns against 21 ns, about 30 s more of one core
over a first sync of Bitcoin (7.6 billion lookups; 2026-12-11, A B B A).
Each growth of the window places every key again, since the count of
slots changes: 57 to 60 ms for 1,000 keys a chain in a window of 6
chains. Each table also keeps a filter of 2 bytes a key, made anew with
its slots, for the match of a whole block in C ("The tip layer", "The
match of a block"): 1.2 MB for a window of 3 accounts.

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
to a peak of 59 MB for a window of 24 MB.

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

## The tip layer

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

**The match of a block** (`Haskoin.Indexer.Wallet.Tip.Match`,
`cbits/haskoin_indexer_match.c`). A pass asks of each output and each
spent output whether the window watches its key, and of each input
whether a table of ids holds the first 12 bytes of its outpoint: about
30,000 lookups for a late block of Bitcoin, nearly all of them no. One
by one in Haskell they took 1.65 ms a block of mainnet in the thread
that applies the blocks, the limit of a first sync then. So a pass first asks
the same lookups of a kernel in C, for the whole block in one call. When
no key and no id is in a table, and the kinds before hold no wallet
transaction, the pass gives back the kinds before: the pass in Haskell
(`exactPass`) would find nothing, as the comment of `passBlock` proves
from its code. Any other block goes through the pass in Haskell: it
alone checks the whole script, and the spends of the wallet transactions
of the block itself, which no table holds. The second caller, which
reads a block of the layer again when keys enter the window, and each
pass of a block of Bitcoin Cash, take the same path. Each table of keys
keeps a filter for the kernel: a word of 64 bits for each 4 keys, in
which each key sets 3 bits. The kernel reads the filter of 32 keys at
once with no branch, and the slots only of the keys that pass it: 0.9 %
of the keys of 16 blocks of mainnet against a window of 3 accounts. The
times are in "Measured". The module header gives the designs that were
measured and rejected: the same lookups with no filter (2 to 4 times
slower), and a test on the sorted key sets, about twice as fast with
the block out of the cache, which needs a third sorted set from each
reader and has nothing for the second caller.

The tip layer folds when it holds 244 blocks: the oldest 144 go to the
store, and 100 stay, as in the whole index.

**Larger folds far behind the node.** A fold has a cost that does not
depend on its size: its files, and the waits for the drive that make them
durable, two since a fold syncs its files together ("The fold and the
journal"). A first sync of Bitcoin would make about 6,800 folds of 144
blocks. So while the index is far behind its node, more than 4,032
blocks below the best block that the RPC names for the read, the layer
folds when it holds 532 blocks, and 432 go to the store: 3 times fewer
folds, with the same writes in the same order and one commit each. The
best block of the read, not the node's headers: a node that downloads
the chain has its headers days ahead of its blocks, the download is then
the limit, and larger folds would only keep more blocks on a pruned
node. Below the threshold, a catch-up makes 28 folds of 144 blocks at
most (4,032 / 144): every ordinary start folds as before. The price is
the size of the layer, up to 531 blocks in place of 243: their key sets
on the drive (below), 0.72 GB on Bitcoin and 2.4 GB with full blocks of
Bitcoin Cash; the ids that the follower keeps of their transactions,
about 79 MB on Bitcoin ("The follower of wallet mode"); and the blocks
that a pruned node keeps above the folded height ("Driving the node").
Both numbers are settings of `Wallet.Index`, which the specs lower.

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
of 243 such blocks held 2.65 GB of memory ("Measured"), against
some tens of megabytes for the rest of the index, and the layer holds up
to 531 blocks far behind the node. They are read only when keys enter
the window, a search of a few pages in each block, and by a fold, once,
in order. So the sets are written to files of the folder, which are
mapped into memory, read only, and whose names are deleted at once: they
read as any bytes, and the system keeps their pages in memory or drops
them as it does for any file. The cost: a search reads back from the
drive the pages that the system dropped, 338 ms instead of 94 for 1,000
keys in 100 blocks of 32 MB ("Measured").

The blocks share these files. A file holds 16 MiB, the sets of 110 to
160 late blocks of Bitcoin; each block takes its next bytes, and a block
that does not fit starts a new file, as large as its sets when they are
larger than that. The sets of a block are a slice of the mapping of its
file: the room of a file on the drive goes when the collector finds the
last of its slices unused, once all its blocks left the layer, so the
layer takes up to one file more than its sets. A write never touches the
bytes of one before it, so a slice never changes. Rejected: a file for
each block, made, mapped and deleted 900,000 times in a first sync of
Bitcoin, which took 44 s of the thread that applies the blocks, beside
22 s for the writes themselves (2026-12-25). For 9,500 blocks from height
836,000, the sets took 1.8 and 2.2 s with a file for each block, and 0.9 s
in each of four runs with the shared files.

A full drive or a mapping that fails
throws before the step that connects the block writes anything; an error
of the drive on a mapped page ends the program (`SIGBUS`), and a start
reads the tip layer again from the node. A stop leaves no file; a stop
between the creation of a file and the deletion of its name leaves a
file whose name ends with `.new`, which a start of the store deletes.
Rejected: the sets of small blocks in memory, outside the heap (53 MB
more at the peak of a first sync of Bitcoin); a file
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

## The wallet store

The folder of a generation holds, besides the files of the window:

| File | What it holds |
|---|---|
| `manifest` | which files hold the store and how much of each; written last, its rename commits a fold |
| `blocks.dat` | a line of 180 bytes for each block up to the folded height, the format of the whole index |
| `records.dat` | each transaction that the wallet keeps, whole, by its number |
| `records-keys.dat` | the table of first keys of `records.dat` (`Sediment.Run`) |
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
txids 12 26 5b2f0c9e7a1d4836
spenders 12 9 e07c41d89b36f25a
addresses 12 2013 38a6d5f01c7e9b42
journal 12 4410 94e1b7302fd8c65d
seen
haskoin-indexer-seen 1
...
```

`blocks` counts the lines of `blocks.dat`. `records` gives the bytes of
`records.dat`, of its table, and where the last block of the table
starts, which the next fold goes on from. Each of `txids`, `spenders`,
`addresses` and `journal` gives the number of its file, its count of
records, or of bytes for the last two, and its checksum in 16
hexadecimal digits.

**The checksums.** The manifest holds the checksum (XXH64) of each file
that never changes once written: the four files with a number, and the
files of the seen set. It is computed when the file is written, before
its sync. A fold and an undo write the four files anew from those before,
and would give the bytes of a damaged file a good checksum. So each first
compares the four files before any write: the three that it reads by the
descriptors of the open store, and the journal as the store holds it in
memory, so that a sound file put in the place of a damaged one does not
pass; the first
step of a merge does the same with the files that the merge reads ("The
manifest" of [the seen set](seen-set.md)). A file that differs throws
`DamagedFile` from the fold, the undo or the merge: nothing is committed,
and the program ends with a line that names the file and says to copy the
file `descriptors`, delete the index and build it again, and with the exit
code 78. A start on an index from before the checksums ends with the same
advice and the same code, before its node starts. Nothing repairs a file,
and a new first sync does not help, as it
links the files of the seen set. A start and an answer compare nothing;
`checkStore` compares every file when asked, and says when `blocks.dat`,
`records.dat` or its table is shorter than the manifest needs. Those three
have no checksum: each fold appends to them, so it would have to read
them whole each time.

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

## The fold and the journal

A fold takes every block of the tip layer but the newest 100 ("The tip
layer"). It appends their lines to `blocks.dat` and their records to
`records.dat` and its table, writes new files of ids, spenders,
addresses and journal, adds the keys of all their outputs to the seen
set, then writes the manifest that names all of it: its rename commits
the fold. The files of the commit before are deleted after. The changes
of an unknown key lose the spends of outputs that its record does not
hold, so that the journal undoes exactly what the fold did; an unknown
key with no record whose spends are all such outputs gets no record.

**A fold on the drive.** Every file that a manifest names is whole on
the drive before the manifest takes its name. A sync is a wait for the
drive, and syncs that run at the same time share one wait: on the drive
of the test machine (ext4), six files of a fold took 36.9 ms synced one
after the other and 13.7 ms synced by six threads at once, and the sync
of the folder after a rename 8.8 ms more for each renamed file. So a
fold works in four stages. It writes every file with no sync: the lines
and records appended past the counts of the manifest, the four files of
its commit number under their last names, the runs of the seen set, then
the new manifest under another name. It syncs all of them and the folder
together, in threads, 16 at once at most, since a fold of very large
blocks writes many runs and each sync holds a descriptor. It renames the
manifest, which commits the fold, and syncs the folder. Then it deletes
the files of the commit before. The list of the files to sync is a
function of the manifest on the drive and the new one alone, and one
function commits a fold, so that no file can be left out. A crash before
the rename leaves the manifest before, and files that no manifest names,
which a start deletes. Rejected: a sync of each file when it is written,
about 15 waits a fold, 81 ms a fold for the small files alone in a whole
first sync of Bitcoin. An undo, a step of a merge and a new store write
fewer files and keep a sync for each.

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

**The recent ids during a sync.** Until the first sync, or a new first
sync, has ended, no step writes `recent-ids`: the recent ids change in
memory only. The answers refuse every question about addresses and
transactions meanwhile ([answers.md](answers.md), "During a sync"), so
`hw` learns no id that the file would have to keep. Each write costs two
waits for the drive, one for the file and one for its folder, in the one
thread that applies the blocks; a first sync made one for each block
that holds a transaction of the wallet, and one for each fold of such
blocks. Without them the sync of testnet4 took 26.4 s in place of 33.4 (four
syncs each), and that of mainnet 887 s in place of 966 (one each,
2026-12-25). The end of the sync writes the file whole, then deletes the mark
of the sync (`first-sync`, or `carried-ids`), then gives the wallet to
the answers. So:

- In a folder without a mark, `recent-ids` holds every id that a client
  can have learnt. After a stop between the write and the deletion, the
  next start ends the sync again. So does the follower itself, after a
  pause, when a write of the end fails, on a full drive for example.
- A start during a sync finds the file missing or old. It reads the
  blocks above the store again, which brings their ids back. The id of a
  block that left the chain during the stop does not come back, and is
  not named left: no client can have learnt it from the index.
- The ids that `hw` holds from before a new first sync are in
  `carried-ids` or in `left-ids`, which are written as ever.
- The deletion of a mark is not synced. A loss of power soon after may
  bring the mark back, when `hw` has learnt ids. They are in the file, so
  a start reads it during a sync too, and the sync that goes on does not
  change it before its end.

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
follower. One function there, `withRecent`, decides whether the recent
ids are written. The spec of the cases stops a run at each of its writes, on a
chain with folds, an unknown key, a spender and a reorganisation below
the fold, also with larger folds and a fold at the switch: each start
finds the store as before the step or after it, and goes on to the same
files as a run that did not stop.

## What the wallet index gives that the whole index does not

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
does. In each chain of four addresses or more, the address paid first is
placed past the window of that payment. It enters the window after the
block that paid it, which is read again from the tip layer, or is
unknown when the block was folded before; the comparisons check every
address that the window watches and that is not unknown.

## Measured

Release builds, with the benchmark `wallet-index` unless said, A B B A.

- **The window.** 100,001 keys a chain: 2.8 MB of memory a chain (1.2 MB
  of keys and 1.6 MB of slots), whatever the count of chains (2026-12-08,
  with slots exactly twice the keys). On the drive, 12 bytes a key: 1.2
  MB a chain, 24.0 MB for 20.
- **The start.** On regtest, an index of 3 accounts (6 chains of 100,000
  keys and more, 600,006 keys): the window takes 16.8 MB, 28 bytes a
  watched address, so each account of 200,000 addresses adds 5.6 MB
  The opening of the wallet alone, with 4 threads of the
  runtime, in a build with `-O1` as the release: 32.1 MB allocated, a
  largest live heap of 24.1 MB and 56 MiB that the runtime held, when
  the keys stay bytes (2026-12-09; a list of keys took 557.5 MB, 58.9 MB
  and 191 MiB). A first start, which derives the keys: 31.3 MB allocated
  and 115 MiB. The program that follows its node, 15 s after it has the
  node's chain: 81 and 83 MB resident, 3 to 5 MB of them freed lazily
  (`LazyFree` in `/proc/PID/smaps_rollup`: the system takes them back
  only when it needs memory); the largest live heap 25.7 MB. The memory
  that the program writes itself is 49 to 53 MB (`Private_Dirty`): the
  live heap, 25 MB, 24 MB of it the window, and the runtime's areas of
  allocation, 4 MB for each thread that runs. Rejected: `+RTS -A1m`,
  which takes 14 MB of these away, but the whole index allocates more
  with it; on a first sync of testnet4 it took 158 and 162 s against 161
  and 170 s, and the derivation of 100,000 keys 0.85 s against 0.73 s
  (2026-12-11). The binary is 24 to 27 MB more of pages that the system
  shares with its cache of files.
- **The add.** On testnet4 with `--node`, a start that adds an account of
  2 chains, which blocks paid long before, to an index of one account,
  stopped once it follows the node (2026-12-09, `-O1`, `-N` of 24
  threads): 27.4 GB allocated, a largest live heap of 44.7 MB, 238 MiB
  that the runtime held and 225 MB resident. A start of the same index
  that adds nothing: 98.6 MB, 33.4 MB, 152 MiB and 91 MB. Most of the
  allocation is the derivation, 6.4 GB a chain, which runs twice for each
  added chain: for the question, then at the open, which does not take
  the keys of the question, since a start after a stop that followed the
  yes asks none. The check of the seen set alone holds 4.4 MB more than
  the store. The answers for the 4,000 first addresses of the four chains
  and the 27 files of the index were the same as before the change that
  kept the keys as bytes, byte for byte.
- **The derivation.** The first window of a chain of an extended public
  key, 100,000 keys: 2.05 s on one core, 20 µs a key, and 0.72 to 0.75 s
  on four, each with as many threads of the runtime (`-N1`, `-N4`). With
  `-N` on a machine of 24 cores, as the program runs, 3.0 s and 1.6 to
  1.8 s. The derivation allocates, and its collections stop all 24
  threads: 64 kB a key, 6.4 GB for the chain (testnet4, 2026-12-09, `-O1`).
- **A lookup.** In the outputs of a block as the scan writes them, in a
  window of 6 chains: a hit 635 to 696 ns, allocating 11,896 bytes, since
  it checks the whole script ("The whole script"); a miss 16.8 to 17.1 ns
  with no byte allocated (2026-12-11, release build of 7608faf). A miss
  costs what it did before the whole script: 13.5 ns in a window of one
  chain, 24 to 25 ns in a window of 20 chains, whose 58 MB do not fit the
  cache. A match on a chain of an extended public key: 25 µs for a
  script, 27 to 38 µs for an output of a block, almost all of it the
  derivation of the script.
- **A block.** 3,001 transactions, 6,001 outputs and 6,000 spent
  outputs, to a wallet of two chains: 0.9 to 1.7 ms and 2.1 MB allocated
  when no output pays a watched key; with 10 outputs that pay one, 5
  wallet transactions, 7.0 to 11.2 ms in a folder in memory and 20.2 MB
  allocated, 37 to 43 ms on an ext4 drive: the files written with a flush
  to the drive (the window, which the uses grew, and the recent ids) take
  the rest. Its key sets are 144 kB, on the drive ("The key sets on the
  drive").
- **The match of a block.** On 2026-12-12, 16 blocks of mainnet from
  heights 478,000 to 895,003, none of which pays the test wallet of
  BIP 39, against a window of its 3 accounts (600,000 keys) and tables
  of 1,000 and 50 ids; a program apart built with `-O2`, the median of
  101 calls on one core, two runs, at a load of 4 to 7:

  | | Before (`exactPass`) | After (`passBlock`) |
  |---|---|---|
  | Block and tables in the cache | 358 to 716 µs | 42 to 79 µs |
  | Every cache emptied before each call | 747 to 1,489 µs | 209 to 374 µs |
  | Every cache emptied but for the filters and the tables of ids | | 144 to 251 µs |

  A block of 9,000 to 16,700 keys passes 34 to 264 of them to the slots.
- **A fold.** 144 blocks of one transaction each: 67 to 82 ms, and 41
  kB written, with 0 or 5 blocks that pay a watched key; with 10,000
  wallet transactions in the store, 68 to 75 ms and 841 kB written, as
  the files of ids and of addresses are written whole. The cost of the
  seen set for blocks of the size of Bitcoin's is in "The seen set".
- **The tip layer.** Blocks made by `wallet-index tip`, connected to a
  wallet of two chains, with the key sets in memory against on the drive
  ("The key sets on the drive"), 4 threads of the runtime, a load of 1.4
  to 1.7:

  | Blocks | Live heap, memory / drive | Resident, memory / drive | Connection | 1,000 keys enter |
  |---|---|---|---|---|
  | 100 of 32 MB of Bitcoin Cash (899,101 outputs, key sets 1.09 GB), 2026-12-09, on the 8 performance cores | 1,096 MB / 6.8 MB | 3.06 GB / 1.23 GB | 62.9 and 65.0 ms / 73.6 and 74.8 ms | 90.8 and 93.5 ms / 94.2 ms, or 338.3 ms |
  | 243 of the same, once each (key sets 2.65 GB) | 2.65 GB / 6.9 MB | 6.0 GB / 1.23 GB | | |
  | 243 of 1 MB of Bitcoin (8,809 outputs, key sets 38.5 MB) | 45.4 MB / 6.9 MB | 143 and 144 MB / 113 MB | 1.1 and 1.2 ms / 1.4 ms | 93.4 and 94.3 ms / 101.8 and 101.9 ms |

  The resident memory is what the runtime keeps of its heap after it
  made and read the blocks. The slow search of 338.3 ms had 1,791 major
  page faults: other programs had filled the page cache, and the system
  had dropped pages of the key sets, which the search read back from the
  drive, about 0.14 ms a fault. Runs with 177 and 590 such faults took
  114.3 and 183.5 ms.
