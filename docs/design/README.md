# The design of haskoin-indexer

This folder holds the design of an indexer that answers every question
`haskoin-wallet` asks its server, with no database: what each part does,
why it is made so, what was rejected, and the measures that decided it.
It is for contributors. The user documentation is in the other files of
`docs/`.

Each file covers one part. A module of the code names the file and the
heading that explains it.

| File | What it covers |
| --- | --- |
| This file | The summary, what the wallet asks, the principles, the words used, one indexer on a folder, the deletion of a wallet index |
| [settled-files.md](settled-files.md) | The files of the index for the blocks 100 or more below the best one |
| [layers.md](layers.md) | The three layers of an answer: settled files, tip layer, mempool |
| [first-build.md](first-build.md) | The first build: its steps, the machine it takes, its cost |
| [following-the-chain.md](following-the-chain.md) | How the whole index follows the node's files, folds and joins |
| [mempool-and-node.md](mempool-and-node.md) | The node's notifications, the mempool layer, Bitcoin Cash |
| [managed-node.md](managed-node.md) | The node that the indexer runs itself |
| [cost-of-questions.md](cost-of-questions.md) | The cost of each question, measured without HTTP |
| [http.md](http.md) | The answers through HTTP, their JSON, and the comparison with haskoin-store |
| [code.md](code.md) | The layout of the code and its kernels in C |
| [tests.md](tests.md) | How the indexer is tested, and the trial on testnet4 |
| [edge-cases.md](edge-cases.md) | The edge cases of the chain that the design handles, by number |
| [wallet/README.md](wallet/README.md) | Wallet mode: its descriptors, its mode file, and the files about it |
| [build-order.md](build-order.md) | Which steps of the plan are written |
| [choices.md](choices.md) | Why these choices |
| [decisions.md](decisions.md) | The decisions of the maintainer, by number |

## Summary

- The indexer keeps **no copy of the chain**. Bitcoin Core's block files
  (`blk*.dat`) and undo files (`rev*.dat`) stay the only place where
  transactions are stored. The indexer adds about 152 GB of files that say
  where things are, a third of them the id of each transaction.
- The indexer has **no database, no write-ahead log and no undo log of
  blocks**: a reorganisation changes only memory. It has a few large files
  that are written once, one flat file that is updated in place, a small
  journal while a fold writes, and the last blocks in memory.
- The **first build** reads every block once, in parallel on all cores, and
  never writes at a random place. On mainnet it took about 6.5 minutes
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
in December 2026, as the scan of step 1 of the build order measured them:
978,161 blocks, 1.49 billion transactions, 3.58 billion inputs, 4.04 billion
outputs, 787 GB of block files and 110 GB of undo files. Witness data is 285
GB of the block files, and 63% of the transactions have some. The sizes of
the files of the indexer follow from these counts; the total, 152 GB,
was measured.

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

## One indexer on a folder

The program locks each folder that it writes in, and holds the lock
while it uses the folder. The code is `Haskoin.Indexer.FolderLock`, and
`Haskoin.Indexer.Run` and `Haskoin.Indexer.Run.Node` take the locks; the module header gives the details.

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
  before anything reads it, for the life of the process (for the time of
  the call, in a program that embeds the indexer: "The program in wallet
  mode"). The data folder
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
  number, which a dead process leaves behind, and a start never deletes
  the lock file of a folder: a start that deleted a file that another
  process holds would lock a new file beside it. Only the deletion of a
  wallet index deletes it, last, under its own lock ("Deleting a wallet
  index", below). The descriptor is closed when the process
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

### Deleting a wallet index

A program that embeds the indexer deletes a wallet index and its node
folder through the indexer, under the locks of a run
(`Haskoin.Indexer.Run.Delete`, whose header gives the steps). `hw`
deleted the folder after a check that nothing answered on the port of
the indexer, which misses a run that holds the locks and does not serve
yet, or no longer: one that starts, one that stops its node, one that a
user started by hand beside a service. A lock is two files, and a copy
of their rule in `hw` could drift from this one.

- **The locks of a start, with no folder made.** The folder of the index,
  then the node folder, in both places. A lock held, or that cannot be
  taken, refuses the deletion with the failure of a start, and nothing
  changes. A folder that is not there is skipped, never made.
- **A whole index is never deleted.** It costs hours to build, and a
  program that embeds the indexer never makes one. Anything else is: a
  wallet index of any version, a damaged one, a set-up that stopped, a
  node folder alone.
- **A node left running** by a killed run is stopped and waited for, as
  the start of wallet mode stops it, before anything is deleted. One that
  cannot be signalled, such as a process of another user, refuses the
  deletion.
- **A marker before the first removal.** The file `deleting` of the
  folder of the index, written whole before anything is deleted, and
  removed just before the lock file. Every start refuses a folder that
  holds it, the program's included, right after the lock of the index
  folder. Without it, a deletion that stopped half way left a folder that
  a later start read as a wallet index with files missing, or as no
  index, with leftovers that a set-up built on. A second deletion
  finishes the work.
- **The lock file last.** The inner folder first, the node folder inside
  the folder of the index in `hw`. In each folder, everything but its lock
  file and the marker, then the marker, then the lock file, then the
  folder. While the folder is there, a start computes the same name of
  its file in the home folder, from the device and the number of file of
  the folder, and the deletion holds that file: the start is refused.
  When the home folder cannot lock, the lock file in the folder is the
  only guard, so it goes last. One window stays, in that case only:
  between the removal of the lock file and that of the folder, a start may
  lock a new file in the empty folder. The removal of the folder then
  fails, and the deletion returns the failure; that start finds no index.
- **The files of the home folder** of the folders deleted go at once: the
  deletion sweeps them ("The files of folders that are gone") after it
  has released its locks.
- **Rejected:** a deletion of the lock file first, which would let a start
  lock a new file in a folder half deleted when the home folder cannot
  lock; and a check of the port, the way of `hw`, which sees only a run
  that serves.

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
