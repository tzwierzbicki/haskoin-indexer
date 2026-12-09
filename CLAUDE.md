# haskoin-indexer

`haskoin-indexer` answers the questions that haskoin-wallet (`hw`) asks its
server, in the place of haskoin-store, and has no database. It reads the
block and undo files of a Bitcoin Core node on the same machine, which must
not be pruned. It keeps flat arrays and sorted files of its own for the
blocks that are 100 or more below the best block, and the last blocks and
the mempool in memory. It is Haskell, with kernels in C for the first
build.

`architecture.md` is the design: the files, the first build, how the indexer
follows the chain, the tests, the build order and the decisions still open.
Its section "Build order" says which steps are written and which are not.

## How this file is kept

This file is loaded into every session, so each line costs tokens every time.
It has three parts:

- **The rules**: everything above `## Feature notes`. Only the maintainer
  changes them. If a change makes a rule out of date, say so in your report
  and leave the rule alone.
- **The feature notes**: the index of the files of `claude-notes/`, one file
  for each kind of feature. A file costs tokens only in the sessions that
  work on its feature.
- **The working notes**: the last section. It holds only what applies to
  every session, whatever the feature.

Claude owns the working notes, the files of `claude-notes/` and their index,
and keeps them without asking, by the rules below.

### Rules for the notes

The notes save the next session the research this session paid for.

- **Before the work.** Read each file of `claude-notes/` that the index names
  for the task, before you read the code.
- **When to add.** Something about this repository took real effort to find
  out (several searches, a failed build or test run, a wrong first approach),
  and it would take that effort again. At the end of a task, ask what would
  have saved the most effort, and write that down, or nothing.
- **Where it goes.** What helps on one kind of feature goes to the file of
  that feature. What helps whatever the feature goes to the working notes:
  the build, the tests, the layout of the code, a trap that any change can
  fall into. A fact has one home: another file points to it.
- **A new file.** When no file fits, create one, named after the feature. Add
  its line to the index in the same change: the file, then when to read it,
  in one or two lines. A file starts with a title and what it covers. Delete
  a file, and its line, when nothing is left in it.
- **What to leave out.** What one `grep` or the module names show. The story
  of a task. What matters to one task only. The maintainer's decisions and
  preferences, which go to memory. What the rules, the README or a module
  header already say: point to it instead. When a note covers what a memory
  says about the repository, trim that memory to what is left.
- **Only what was checked.** An entry states what this session saw in the
  code or in a run. Never a guess.
- **Form.** The task or the symptom first, then what to do. Name files and
  functions, never line numbers. An entry of the working notes is one or two
  lines. An entry of a feature file is four lines at most. Put it under the
  heading it fits, and add a heading only when none fits.
- **Upkeep.** Update an entry instead of adding a second one. Fix or delete
  an entry in the same change that makes it wrong, and at once when you find
  one wrong.
- **Size.** 80 lines at most for the working notes, and 120 lines at most for
  a file of `claude-notes/`. When one is full, merge entries or drop the
  least useful one before adding. A feature file that stays full is split in
  two, by the parts of its feature.
- **Report.** Name each change to the notes in one line of your report.

## Build and test

- Build: `haskell-dev build`
- All tests: `haskell-dev test`
- One spec: `haskell-dev test WORD` (a word of the module name; `--match`
  narrows it)
- Documentation: `haskell-dev docs`, with no warning about broken markup
- `haskell-dev` is a script of [jprupp/tools](https://github.com/jprupp/tools),
  shared with the other packages, and not a file of this repository. It must
  be on the `PATH`. Its settings for this package go in `haskell-dev.toml`.
  A change to the script itself is a change to jprupp/tools.
- `stack build` and `stack test` are the release build. Do not mix them
  with `haskell-dev` in one session: each switch compiles everything again.
- `haskell-dev` builds without optimisation. Never time the indexer with it:
  a speed is measured with the release build.

## Documentation

A change is not finished until the documentation it affects is updated, in
the same change. Check each of these:

- `README.md`: search it for every command, option, route and message the
  change touches, and update each section concerned. A new section also goes
  in the table of contents. In the `console` blocks, each command must still
  run and each output must be what the new build prints, word for word:
  check it against the test that pins it, or against a run of the new
  indexer on a regtest node, with its files in a scratch folder. Version
  numbers name the version in `package.yaml`, even before it is released.
- `architecture.md`: update the section concerned when a change touches a
  file format, a step of the first build, how the indexer follows the chain,
  or an answer that differs from haskoin-store. When a measurement replaces
  an estimate, write the measured number there.
- `CHANGELOG.md`, under `[Unreleased]`: meaningful high-level features only,
  not small details or housekeeping.
- Haddock: for every new declaration, and for each module header and comment
  the change made wrong.

Documentation explains the purpose of the code, not only its behaviour: what
problem a module, type or function solves, why it is designed this way, the
trade-offs and the alternatives it rejects, when to use it and when not. New
README material goes in the section where a reader would look for it.

If a change needs no documentation update, say so in your report, with the
reason.

## Feature notes

Read a file before any work on what its line names.

- `claude-notes/node-files.md`: before work that reads the node's block or
  undo files, or on the modules of `Haskoin.Indexer.Node` that read them.
- `claude-notes/scanner.md`: before work that scans blocks, or that changes
  the scanner kernel in C, its record or its binding.
- `claude-notes/files.md`: before work on a file of the index, or on the
  modules of `Haskoin.Indexer.Files`.
- `claude-notes/first-build.md`: before work on the first build, the modules
  of `Haskoin.Indexer.Build`, the router kernel, or the benchmark
  `first-build`.
- `claude-notes/answers.md`: before work on the answers, the modules of
  `Haskoin.Indexer.Settled`, or the benchmark `answers`.
- `claude-notes/tip.md`: before work on the tip layer, a fold, a join of
  base and recent, the modules of `Haskoin.Indexer.Layers` and
  `Haskoin.Indexer.Follow`, or the benchmark `follow`.
- `claude-notes/web.md`: before work on the routes, the modules of
  `Haskoin.Indexer.Web`, the gate, the program in `app/`, or the timing
  and load against haskoin-store.
- `claude-notes/compare.md`: before work on `bench/check/store_compare.py`
  or `bench/check/hw_trial.py`, or a run of either.
- `claude-notes/hw.md`: before a trial of `hw` against the indexer.
- `claude-notes/managed.md`: before work on the node that the indexer
  runs, the modules of `Haskoin.Indexer.Managed`, the download of Bitcoin
  Core or of Bitcoin Cash Node, a trial of a start with no `--node`, or
  a spec that runs the program itself.
- `claude-notes/node.md`: before work on the RPC, the ZeroMQ channel, the
  mempool layer, `Follow.Node`, `/health`, publishing, the options of the
  program, or a run against a node.
- `claude-notes/wallet.md`: before work on wallet mode, the modules of
  `Haskoin.Indexer.Wallet`, descriptors, the export of `hw`, or a pruned
  node on regtest.
- `claude-notes/wallet-store.md`: before work on the wallet index of
  wallet mode: its window, tip layer, store, folds and journal, or the
  benchmark `wallet-index`.
- `claude-notes/wallet-follow.md`: before work on the follower of wallet
  mode, the modules of `Haskoin.Indexer.Wallet.Follow`, or a trial of it
  against a node.
- `claude-notes/wallet-rest.md`: before work on the REST interface of a
  node, `Node.Rest`, `Haskoin.Indexer.Wallet.Rest`, or a measure of it.
- `claude-notes/wallet-seen.md`: before work on the seen set of wallet
  mode, the modules of `Haskoin.Indexer.Wallet.Seen`, its coder in C, or
  the benchmark `seen-set`.
- `claude-notes/wallet-web.md`: before work on the answers of wallet
  mode, the modules of `Haskoin.Indexer.Wallet.Web`, or their specs.

## Working notes

### The packages around this one

- What `hw` asks: the record `Store` of
  `../haskoin-wallet/src/Haskoin/Wallet/Store.hs`. `webStore` there gives the
  request of haskoin-store for each question.
- The routes and their parameters are in `Haskoin/Store/WebCommon.hs` of
  `../haskoin-store-data`, and the JSON of each answer in
  `Haskoin/Store/Data.hs`.
- How the mempool changes a balance: `applySummary` of
  `../haskoin-store/src/Haskoin/Store/Database/Query/Pooled.hs`.
- How haskoin-store listens to its node: `NodeZmq.hs`, a ZeroMQ subscriber
  written without a library, and `NodeRpc.hs`, in
  `../haskoin-store/src/Haskoin/Store`.
- `../haskoin-core` is its master, not the 3.0.0 that Stack builds: read
  the sources in use from `stack unpack haskoin-core-3.0.0`.

### Traps

- haskoin-core records have no field selectors: a module that reads
  `header.prev` needs `OverloadedRecordDot` and the import `BlockHeader (..)`.
- A record update of a field name that several types share is ambiguous:
  build the value with its constructor. A module that reads `.field` of a
  type of this library imports the type with `(..)`.
- For a timing, compile a throwaway program apart: `stack exec -- ghc -O2
  -optc-O2 -threaded -XGHC2024 -isrc -Icbits -outputdir DIR prog.hs cbits/*.c`;
  `app/Main.hs` needs a stub `Paths_haskoin_indexer` (`version`). A release tree:
  `-package haskoin-indexer`, and for `vector` `-package-id` (`ghc-pkg field vector id`).
- Run every program on mainnet data in `systemd-run --user --scope -p
  MemoryMax=40G -p MemorySwapMax=0`: a leak outside it stops the session too.
- Timings that read or write the drive drift slower run after run, also
  from a cool drive (whole builds: 475 to 777 s in 2 hours): run A B B A.
- On a processor of performance and efficiency cores, a run's threads land
  on either (a call: 28 or 33 ms): `taskset -c` to `/sys/devices/cpu_core/cpus`.
- The program and the benchmarks run with a time slice of 1 ms (`-C0.001`);
  measures before 2026-12-06 ran with 20 ms: compare under `+RTS -C0.02`.
  A running program's tick: `it_interval` of its timerfd, `/proc/PID/fdinfo`.
- A haskoin-core hash has no exported constructor: `decode` its 32 bytes, or
  read hex (`Hash256` in the order of the hash, `TxHash` reversed).
- hspec: data loaded inside `ioProperty` is loaded for every case. Load it
  once with `beforeAll`.
- CI runs all the specs in one process, `haskell-dev test` in 8: a spec that
  depends on what others left fails on CI only. Check: `spec +RTS -N4 -H3g`.
- Before a helper is written in a spec, look in `test/Haskoin/Indexer`:
  `RegtestData` loads the regtest data (`…From cashRegtest`: of Bitcoin Cash
  Node), `RegtestReads` gives it through the readers, `Hex` decodes hex.
- Python that imports `generate.py` leaves a `__pycache__`: run it with `-B`.
- Stack compiles a `.c` file again only if it is newer than its `.o`: touch
  the `.c` files after new `cc-options`, or an `rsync -a` into a release tree.
- `cbits/check/run.sh` runs the kernels under the address and
  undefined-behaviour sanitizers. A new kernel adds a `*_check.c` there.
- `OverloadedStrings`, `DerivingVia`, `TypeFamilies` and `PatternSynonyms`
  are not part of GHC2024: a module that needs one names it in a pragma.
- `haskell-dev docs` refuses an instance that names a constructor which its
  module does not export (export it with `pattern`); `(t'Name')` after a
  parenthesis, a slash, for emphasis or alone (write `Mbit\/s`); a `t'Name'`
  link in a grid table; one capitalised word in double quotes: a module link.
- Two benchmarks in one `source-dirs` need explicit `other-modules` in
  `package.yaml`, or hpack makes each main a module of the other.
- Stack does not compile a file again after `touch`: prove "no warning" in
  a copy with `--ghc-options=-fforce-recomp`. `stack path --dist-dir` is relative.
- A local binding without arguments, such as `stop = Left . Stopped rank`,
  is not generalised under GHC2024: give it a signature.
- `pkill -f` and `pgrep -f` match the shell that runs them: stop a program
  by the pid of `$!`, kept in a file. `(cd X && cmd) &` gives the subshell's.
- What code allocates: `GHC.Conc.getAllocationCounter` of the thread, exact
  (`getRTSStats` counts at collections only); the heap by type: `+RTS -hT`.
- A strict `Map` whose values look up the map loops: use `Data.Map.Lazy`.
  Under `-threaded` the spec then hangs with an idle processor, silently.
- An `IORef` that every request changes with `atomicModifyIORef'` blocks them
  all on a black hole when one is pre-empted: `readIORef` an evaluated value.
- A `try` of `SomeException` takes a stop (Ctrl-C, SIGTERM), which comes
  from another thread, for a failure: `trySync` of `Haskoin.Indexer.Exceptions`.
- `crypton` 1.1.5, which haskoin-core hashes with, has no code for the SHA
  instructions of the processor (none in its library): hence our SHA-256 in C.
- The formats of `blk`, `rev` and `xor.dat` are checked against Bitcoin Core
  32.1: `test/data/regtest/README.md` says what the check proves, the layout
  of the undo data, and `chain.json`, the node's own account of the chain.

