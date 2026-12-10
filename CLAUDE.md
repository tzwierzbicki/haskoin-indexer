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
Everything above the feature notes is the rules: only the maintainer changes
them. If a change makes a rule out of date, say so in your report and leave
the rule alone. Claude owns the feature notes (the files of `claude-notes/`
and their index) and the working notes, and keeps them without asking:

- **Before the work**, read each file of `claude-notes/` that the index names
  for the task, before you read the code.
- **At the end of a task**, follow `claude-notes/README.md` to add, change or
  delete a note, and name each change in one line of your report.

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

- `claude-notes/node-files.md`: the node's block and undo files, their readers in `Node`.
- `claude-notes/scanner.md`: scanning blocks, the scanner kernel in C and its binding.
- `claude-notes/files.md`: a file of the index, `Haskoin.Indexer.Files`.
- `claude-notes/first-build.md`: the first build, `Build`, the router kernel, benchmark `first-build`.
- `claude-notes/answers.md`: the answers, `Settled`, benchmark `answers`.
- `claude-notes/tip.md`: the tip layer, folds, base and recent joined, `Layers`, `Follow`, benchmark `follow`.
- `claude-notes/web.md`: routes, `Web`, the gate, `app/`, timing and load against haskoin-store.
- `claude-notes/compare.md`: `store_compare.py`, `hw_trial.py` and their runs.
- `claude-notes/hw.md`: a trial of `hw` against the indexer.
- `claude-notes/managed.md`: the node the indexer runs, `Managed`, node downloads, a start with no `--node`, a spec that runs the program.
- `claude-notes/node.md`: RPC, ZeroMQ, the mempool layer, `Follow.Node`, `/health`, publishing, program options, a run against a node.
- `claude-notes/wallet.md`: wallet mode, `Wallet`, descriptors, the export of `hw`, a pruned regtest node.
- `claude-notes/wallet-store.md`: the wallet index: window, tip layer, store, folds, journal, benchmark `wallet-index`.
- `claude-notes/wallet-follow.md`: the follower of wallet mode, `Wallet.Follow`, its trials.
- `claude-notes/wallet-rest.md`: a node's REST interface, `Node.Rest`, `Wallet.Rest`.
- `claude-notes/wallet-seen.md`: the seen set, `Wallet.Seen`, its coder in C, benchmark `seen-set`.
- `claude-notes/wallet-web.md`: the answers of wallet mode, `Wallet.Web`, their specs.
- `claude-notes/measuring.md`: a timing, a measure of speed or of allocation.
- `claude-notes/tests.md`: a spec and its data, a kernel check, a failure on CI alone.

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
- Run every program on mainnet data in `systemd-run --user --scope -p
  MemoryMax=40G -p MemorySwapMax=0`: a leak outside it stops the session too.
- A haskoin-core hash has no exported constructor: `decode` its 32 bytes, or
  read hex (`Hash256` in the order of the hash, `TxHash` reversed).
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
- Stack compiles a `.c` file again only if it is newer than its `.o`: touch
  the `.c` files after new `cc-options`, or an `rsync -a` into a release tree.
- A local binding without arguments, such as `stop = Left . Stopped rank`,
  is not generalised under GHC2024: give it a signature.
- `pkill -f` and `pgrep -f` match the shell that runs them: stop a program
  by the pid of `$!`, kept in a file. `(cd X && cmd) &` gives the subshell's.
- A strict `Map` whose values look up the map loops: use `Data.Map.Lazy`.
  Under `-threaded` the spec then hangs with an idle processor, silently.
- An `IORef` that every request changes with `atomicModifyIORef'` blocks them
  all on a black hole when one is pre-empted: `readIORef` an evaluated value.
- A `try` of `SomeException` takes a stop (Ctrl-C, SIGTERM), which comes
  from another thread, for a failure: `trySync` of `Haskoin.Indexer.Exceptions`.
- `crypton` 1.1.5, which haskoin-core hashes with, has no code for the SHA
  instructions of the processor (none in its library): hence our SHA-256 in C.
- A timing or a measure of speed: `claude-notes/measuring.md`. A spec, its
  data, a kernel check, or a failure on CI alone: `claude-notes/tests.md`.
