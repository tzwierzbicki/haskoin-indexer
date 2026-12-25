# Using the indexer as a library

A program can run a wallet index of its own, with the node that the
indexer runs, without the program `haskoin-indexer`: haskoin-wallet (`hw`)
does so, so that its user installs `hw` only. The module
`Haskoin.Indexer.Embedded` is the whole interface for that. It runs what
the program runs in wallet mode, with the same files and the same
answers, but it asks no question, reads no standard input, writes its
lines through the caller, and returns a typed failure in the place of an
exit code. Its Haddock documents each call: what it does, what it never
does, and its failures.

Use the program instead for a whole index, or for wallet mode beside a
node that you run: the interface runs a wallet index with a node of its
own only.

## The build

The library is not on Hackage. A program pins it by commit in its
`stack.yaml`, with the packages that this repository pins, under the
resolver of this repository (`nightly-2026-12-18`):

```yaml
resolver: nightly-2026-12-18
extra-deps:
  - git: https://github.com/jprupp/haskoin-indexer.git
    commit: COMMIT
    subdirs:
      - .
      - vendor/recv-0.1.3
  - git: https://github.com/jprupp/haskoin-core
    commit: COMMIT
  - git: https://github.com/jprupp/haskoin-client
    commit: COMMIT
  - secp256k1-haskell-3.2.0
  - warpy-0.1.0
  - warpy-server-0.1.0
```

- `COMMIT` is the full hash of 40 characters of the commit of this
  repository: Stack refuses a short one for a git dependency.
- `subdirs` takes the package and the copy of recv in `vendor/`
  ([vendor/README.md](../vendor/README.md) says why it is there).
  Without it, the build takes recv of Hackage, and the server loses what
  the copy gives it.
- haskoin-core 5 and haskoin-client are not on Hackage yet: use the commits
  that this repository's `stack.yaml` names. The other packages are
  releases of Hackage that the snapshot does not have, or has in an older
  version.
- The library needs the C libraries `secp256k1` and `zlib`
  ([Install](install.md)).
- The program links with `-threaded`: the start of the node runs in a
  bound thread (`forkOS`), which the non-threaded runtime refuses.

## GHC and runtime options

This repository's `stack.yaml` builds every package with `-O2`
(`ghc-options: "$everything": -O2`), and the measures of the design
([`design/`](design/README.md)) are of that build. A program that embeds the indexer gives the same, for
its own packages and for the packages of the indexer.

The program `haskoin-indexer` runs with `-N` (every core) and a time slice
of 1 ms (`-C0.001`, in `package.yaml`), and cuts the allocation area of
the runtime into pieces (`-n256k`). A run of the interface sets the
count of capabilities itself, to its `cores`, for the time of the run.
GHC sets the time slice only at the start of a process, so a program that
embeds the indexer runs it with its own slice: 20 ms, GHC's default, in
haskoin-wallet. That slice costs nothing measurable. On 2026-12-14, the
release program ran wallet mode on Bitcoin mainnet with its own slice
and with `+RTS -C0.02 -RTS`, the same build, two runs each:

| | Slice of 1 ms | Slice of 20 ms |
|---|---|---|
| First sync of a wallet, from a node that has the chain | 1,361 s and 1,341 s | 1,371 s and 1,351 s |
| Largest resident memory of the first sync | 924 MB and 1,019 MB | 989 MB and 947 MB |
| Mean time of the requests of `hw sync`, 1 client | 3.54 ms | 3.63 ms (+2.4 %) |

The runs of each pair overlap, and the difference of the requests is
within the spread of their runs, 2 to 5 %. A program that embeds the
indexer needs no option of the runtime for it. With `-n256k`, which is read
at the start of a process too, it gives some 2 to 5 % more answers of a
wallet's sync a second. With `--disable-delayed-os-memory-return`, which
the program also sets, a first sync shows about 100 MiB less memory at its
peak.

## The order of the calls

1. `supportedNetwork` and `indexState`: whether the network is one of the
   indexer, and what the folder of the index holds (`NotSetUp`,
   `WalletIndex`, `WholeIndex`, `OtherFormat`, `Damaged`).
2. `roomNeeded` and `checkRoom`: the room of the first sync, and whether
   the drives have it.
3. `findNode`: the `bitcoind` that a start would use, on the `PATH` or in
   the folder of the programs. When it finds none, the caller asks its
   user, then calls `downloadNode`, which downloads the release that the
   indexer knows, checks its SHA-256, keeps the program in the folder of
   the programs, and tells the progress through a callback.
4. `setUpWalletIndex`, after the user's yes to the first sync: the folder
   becomes a wallet index of the accounts given, and the call returns. It
   starts no node and takes no port. Called again after a failure, it
   finishes the set-up.
5. `runWalletIndex`, at each start of the caller's service: it adds the
   accounts given that the index does not follow, starts the node,
   follows the chain and serves on `127.0.0.1`, until SIGTERM or SIGINT.
6. `requestNewSync`, when the user asks for a new first sync, whether a
   run goes on or not: the next start of `runWalletIndex` begins it
   ([A new first sync](#a-new-first-sync)).
7. `indexInUse`, then `deleteWalletIndex` after the user's yes, to delete
   the index and its node ([Deleting an index](#deleting-an-index)).

The accounts are output descriptors, which the caller reads with
`parseDescriptor`: the form that `hw portfolios -v` shows,
`pkh([bc560f95/44h/0h/0h]xpub.../<0;1>/*)#vq597j87`, `wpkh(...)` and
`sh(wpkh(...))`. A descriptor of one chain (`/0/*` or `/1/*`) needs the
other chain of its account in another descriptor of the same list.

## The settings

The settings carry their network in their type, as haskoin-core 5 does:
`Settings n` holds a `Network n`, and `setUpWalletIndex` and
`runWalletIndex` ask for `KnownNetwork n`. A constant such as `btc` gives
both. A caller that learns its network while it runs holds a
`SomeNetwork`, and opens it once with `withNetwork` of
`Haskoin.Network.Constants`, which gives both to the function that it is
handed. `indexState` gives the network of a wallet index as a
`SomeNetwork` (`WalletIndex`), since it reads the name from the folder.

| Field | What it is |
|---|---|
| `network` | One of `btc`, `bch`, `btctest4`, `bchtest4`, `btcreg`, `bchreg` |
| `folders.index` | The folder of the index |
| `folders.node` | The data folder of the node, which no other node uses |
| `folders.programs` | Where `downloadNode` keeps the programs, one folder for each release, and where the indexer keeps the locks that a folder cannot hold. One folder may serve every network |
| `port` | The port of the server, on `127.0.0.1` |
| `nodeProgram` | The `bitcoind` that `findNode` or `downloadNode` gave |
| `log` | Takes each line of the indexer, one whole line at a time, from any thread |
| `newSyncAdvice` | The words that tell the user how to start a new first sync, in every sentence that names that remedy: the log, the failures, the check `wallet` of `/health`, and the answer of a route that refuses an address |

`runWalletIndex` also takes `RunOptions`: `cores`, the cores that answer
and follow (4 by default, as the program). A `cores` below 1 fails the
run at once with `TooFewCores`, before anything starts. A new first sync
is no option of a start: `requestNewSync` asks for it.

## A new first sync

A new first sync reads the whole chain again for every account: the way
out when the index refuses addresses that a block paid before it watched
them, or when its follower stopped with `WalletStopped`. The caller asks
for one with `requestNewSync folders`, and the next start of
`runWalletIndex` begins it, as a start of the program with `--new-sync`
and `--yes`. The log of that start says so: "A new first sync of the
wallet index was requested, and this start begins it.", then the text of
the question of the program, and "The new first sync starts.".

The index keeps the request itself, in a file of one line of its folder,
`new-sync-request`: the id of the request, 32 hex digits, new at each
call, written so that it is whole after a loss of power. The start takes
the request in the write of the mode file that makes the new first sync
durable, and records its id there. So:

- every failure of a start before that write leaves the request for the
  next start: a folder that a run still holds (`FolderLocked`), a drive
  without the room of the new generation, a write that fails, a signal,
  a loss of power;
- no start after that write begins the same new first sync again;
- two calls before a start ask for one new first sync;
- a call while a new first sync runs makes the next start begin
  another, with every account.

The call takes no lock, so that it works while a run holds the folder.
That run goes on as it is, and ignores the request; the next start takes
it. No start deletes the file: it stays, a few bytes, until the next call
replaces it or the index is deleted. A start whose file of the request
cannot be read, or does not hold one id, fails with `Other` and a
sentence that names the file.

How hw uses it, in `hw resyncindexer`:

1. Call `requestNewSync`. On a failure, say it, and change nothing else.
2. Restart the service, or print the command that starts the run by
   hand. The next start begins the sync; a start that fails before the
   sync is durable leaves the request, and the service's next start
   takes it.

hw keeps no mark of its own, and sets nothing in `RunOptions` for the sync.
Before this call, a caller set `newSync` in `RunOptions` at the one start
that began the sync, and lost the request at any failure of that start;
the field is gone.

Its failures: `NoWalletIndex` for a folder with no wallet index;
`ModeRefused`, as a start gives it, for a folder of a whole index, of
both, or whose mode file cannot be read; `Other` when the file cannot be
written, with the reason.

## What the calls never do

- They never read the standard input, and never ask a question.
- They read and write in the three folders of the settings only, and in
  a new folder of the folder of the programs, deleted after, where they
  ask a `bitcoind` its version. They never look at the home folder, at
  `~/.bitcoin` or at `~/.haskoin-indexer`.
- They never end the process, and never write on its standard output or
  standard error.
- They never name an option of the program `haskoin-indexer` in a line
  of the log or in a sentence of a failure, since the caller's user
  cannot give one. Where the program names an option, the sentence says
  the same fact without it, and what to do in other words when there is
  something: "the bitcoind given to the indexer" in the place of "the
  bitcoind of --bitcoind", "Free some room on that drive." in the place
  of "Free some room, or give folders on other drives with --node-data
  and --dir.". The one remedy in the caller's own words is a new first
  sync (`newSyncAdvice`).

## What a run changes in the process

`runWalletIndex` changes four things of the whole process for the time of
the run, and puts each back before it returns, whatever the end:

- the handlers of SIGTERM and SIGINT: its own, which stop the run. The
  caller installs none, and no other thread of the caller may expect
  those signals during the run. The handlers put back are the ones that
  the run found, as they were: GHC's own handler of SIGINT stays one that
  lets a second Ctrl-C end a process that no longer answers;
- the mask of the files that the process makes: 077, so that the files of
  the index are the user's alone;
- the count of capabilities of the runtime: its `cores`. A caller that
  wants another count sets it after the run;
- the locks of the folder of the index and of the node folder, which a
  second run, in this process or another, finds held: it fails at once
  with `FolderLocked`.

`setUpWalletIndex` changes the mask and the locks the same way, and
puts them back too.

So a process makes one of these two calls at a time: two at once would
each put back what the other set, and leave the process without its own
handlers, mask or count. The other calls change nothing of the process.

A run that fails returns its failure, even when SIGTERM or SIGINT comes
while it stops its node after the failure.

## Deleting an index

`deleteWalletIndex folders log` deletes the folder of the index and the
node folder under the locks that a run takes, so that no run can start
on them, or hold them, while they go. `log` takes its lines, as the `log`
of the settings: the wait for a node left running can take minutes, and
the log says why. A folder that is not there is skipped; when neither
is there, the call returns `Right ()` and writes nothing, not even in
`folders.programs`.

In order, it:

1. takes the locks of both folders, as a start takes them, but makes no
   folder. A run that holds one, a run that starts, or a run that stops
   its node: `FolderLocked`, the failure of a start, and nothing changes;
2. refuses a folder that holds a whole index (`ModeRefused` with
   `WholeIndexThere`), which it never deletes. Anything else is deleted:
   a wallet index, one of another format (`OtherFormat`), a damaged one
   (`Damaged`), a set-up that stopped, a node folder alone;
3. stops a node that a killed run left running in the node folder (its
   file `indexer-node`), with SIGTERM, and waits for its end with no
   limit, as a start does. A node that it cannot signal, such as a
   process of another user, fails the call with `NodeNotStopped`, and
   nothing is deleted;
4. writes the file `deleting` in the folder of the index. Until the
   deletion ends, every start refuses the folder (`DeletionUnfinished`),
   and `indexState` says `Damaged`;
5. deletes the node folder, then the folder of the index, or the inner
   one first, each with its lock file last. A link is removed, never what
   it names; a folder given as a link goes, then the link. A folder of
   another filesystem inside them, such as a mount, is not entered: the
   call fails there with `DeletionFailed`;
6. releases the locks, and deletes the lock files of the folders deleted
   from `folders.programs`. Nothing else of that folder changes.

A write or a removal that fails half way, such as a file of a folder
that the user cannot write, fails the call with `DeletionFailed`, the
path and the reason of the system. The file `deleting` stays, so no
start uses the half that is left, and a second call, once the cause is
gone, finishes the deletion. An asynchronous exception, such as a
timeout of the caller, while the call waits for a node deletes nothing;
later, it leaves the file `deleting`, as a failure does. The locks are
released on every way out.

`indexInUse folders` tries the same locks, makes no folder, and
releases them at once: `Just` the `FolderLocked` that a start would get,
else `Nothing`. It is a hint for a question to the user, which also sees
a run that starts or stops: only the locks that `deleteWalletIndex`
holds make the deletion safe.

hw deletes an index so:

1. `indexInUse`, so that the user is not asked when a run holds the
   index;
2. its question to the user;
3. `systemctl --user disable --now` on its service, which waits until
   the run has stopped its node;
4. `deleteWalletIndex`; on `FolderLocked`, a run that the user started
   by hand holds the index, and nothing is deleted;
5. the removal of the unit file of the service.

## The port, before the node

A run takes its port before it starts its node: a port where a server
listens fails the run in a second, with `CannotServe` and the port, and
no node is started. The socket listens once the server runs; a client
that connects before is refused, as by a port where nothing listens.

## Failures

Each call returns `Either Failure`. `describeFailure` gives the sentence
of the indexer for a failure, as the program writes it but with no
option of the program; a caller may write its own from the data of the
constructor. `needsPerson` is true for
the failures that come again at each start until a person acts: a caller
gives them an exit code of their own, so that its service manager stops
starting it again. The program itself ends with 78 (`EX_CONFIG`) for
`IndexDamaged`, and with 1 for the others.

| Failure | When | `needsPerson` |
|---|---|---|
| `CannotServe host port inUse why` | The port cannot be used; `inUse` when another socket listens there | no |
| `TooLittleRoom short` | A drive lacks room for the first sync: which folder, what for, the bytes free and needed | no |
| `NoNodeProgram download why` | No archive of the release for this machine (`NoArchiveFor`) | no |
| `CannotRunProgram path` | `nodeProgram` is no program that the user can run | no |
| `DownloadFailed download why` | The download kept no program: no archive at the address, another SHA-256, no `bitcoind` in it, or a write that failed | no |
| `FolderLocked guarded folder why` | Another run holds the folder of the index or of the node, or a folder cannot be locked | no |
| `ModeRefused folder why` | The folder holds a whole index, both kinds, a wallet index of another network, or one of another format (`DamagedModeFile (OtherFormatVersion v)`); `deleteWalletIndex` on a whole index (`WholeIndexThere`); `requestNewSync` gives it as a start does | no |
| `NodeFolderOfAnother folder owner bytes` | The node folder holds the blocks of a node of another index | no |
| `NoWalletIndex folder` | `runWalletIndex` or `requestNewSync` on a folder that is not set up | no |
| `WalletIndexThere folder` | `setUpWalletIndex` on a folder set up already | no |
| `AccountsRefused lines` | The accounts given: no account of the network, or an account with one chain only, with a line for each | no |
| `TooFewCores count` | `runWalletIndex` with a `cores` below 1 | no |
| `NodeNotStopped folder pid why` | `deleteWalletIndex` found a node that a killed run left running, and cannot signal it, such as a process of another user; nothing is deleted | no |
| `DeletionFailed path why` | `deleteWalletIndex` stopped half way at a path that it could not write or delete; a second call finishes | no |
| `DeletionUnfinished folder` | A start, or `requestNewSync`, on a folder whose deletion stopped before its end | no |
| `WalletStopped sentence` | The follower of the index stopped on a failure that lasts: blocks that the node deleted before the index read them, or a fork below the folds; the sentence says what to do, in the words of `newSyncAdvice` | yes |
| `IndexDamaged line` | A fold, an undo or a merge of the seen set found a file of the wallet index that differs from its checksum, and wrote nothing; or a start found an index from before the checksums. The line says why, and to delete the index and build it again after a copy of its file `descriptors`, which it names | yes |
| `Other sentence` | Any other failure, with its sentence: a file of the request of a new first sync that cannot be written, or, at a start, read | no |

## The node

The node is the one of [The node that the indexer runs](managed-node.md),
pruned as in [Wallet mode](wallet-mode.md), with its files in
`folders.node`. Its ports are in the file `indexer-node` of that folder
([The file indexer-node](managed-node.md#the-file-indexer-node)), which a
test on regtest reads to call the node's RPC and mine.
