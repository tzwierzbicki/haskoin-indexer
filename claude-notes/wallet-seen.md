# The seen set of wallet mode

What to know before work on the modules of `Haskoin.Indexer.Wallet.Seen`
or the coder in C (`cbits/haskoin_indexer_seen.*`). The benchmark
`seen-set` has its own file, `seen-set-benchmark.md`. The C header gives the format of a block, `State` the
manifest and the plan of merges, and `docs/design/wallet/seen-set.md`, "The seen set",
says why.

## Using the modules

- A change is three parts: `writeFold` or `writeStep` writes, the caller
  commits the state (`commitAlone` in the tests and the benchmark), then
  `applyChange` deletes. Never delete before the commit.
- `writeFoldUnsynced` leaves the syncs of its runs to its caller: only the
  fold of the store uses it (`Store.commitFold` syncs them with its other
  files). `writeFold` is durable by itself, and `writeRunFile` keeps its
  syncs for a merge step, which another thread writes: never take them out.
- The first argument of `writeFold` is the runs written at once
  (`runsAtOnce` of the cores). A run waits for its group: a refusal while
  a group waits wrote no file. Pass 1 where a case needs each run written
  as soon as it is gathered.
- After each fold, call `writeStep` until it gives `Nothing`, or a few
  times only: a merge of several steps goes on at the next call. Its first
  argument is the parts written at once: 1 to see each step alone. In the
  specs of the follower, `smallSettings` sets `partsAtOnce = 1` for that.
- A step written in another thread: `Store.writeSeenStep`, then
  `commitSeenStep` on the current store, or `discardStep` of a step that never
  commits. Their specs: `StoreSpec.withPlannedStep` gives the wallets before
  and after the plan, the planned and the written step (file `seen-0-4`).
- A snapshot shares the tables of its writer and holds its files open:
  close it, or its deleted files stay on the drive.
- The record update of a field that `Step`, `RunFile` and `Merging` share
  (`part`, `output`, `inputs`, `bits`) is ambiguous: build the value with
  its constructor.
- The memory of a batch check (`seenMask`): `VU.filter` and
  `VU.findIndices` give a slice of an array of the size of their input,
  so `VU.force` what is kept to the end (200,000 keys on testnet4: 32 MB
  above the store, 4.4 MB forced). Measure it with a probe, `+RTS -hT`.

## Tests

- `haskell-dev test Seen` runs the three specs. The crash tests of
  `WriterSpec` take most of its time: one run of the folds for each point.
- A crash test needs a point between the write of a change and its
  commit (`Written`): without it, a deletion before the commit passes.
- `crashes` fails unless its folds pass a merge of several steps: 6 folds
  of 300 keys lost it at 48 and 56 bits with one step a fold. Keep 8, and
  one run a fold there (`foldKeys = 300`): with two, the merges of one
  step take every step.
- Mutations that the specs catch, worth trying again after a change: the
  drop rule of `afterStep` (`partLow < end`), its keep of `state.merging`
  after a merge of one step, the block of `placeOf` (`below - 2`), a
  deletion of the dropped files inside `writeStep`.
- Mutations of a step beside the folds that the specs catch: each comparison
  of `onlyFoldsSince` (only a linked lineage reads `planned.lineage`), each
  check of `discardStep`, `checkState` in `Store.Manifest.checkedManifest`.
- A fixture that reaches merges of every kind, and the counts of
  `SeenMergesSpec`: model `plan`, `reserve`, the folds, `decide` and the
  schedules in a script, and search policies and ranges (fanIn 3, part 3
  blocks). `Late` and `Held` merge otherwise: 14 commits, no merge of tier 1.
- The writer may hold the numbers of a step in flight (`reserve`) that the
  manifest lacks: tell what a commit made from the manifests on the drive
  before and after it (`SeenMergesSpec.stepOf`), never from `writerState`.
- The property of `settle` (`StateSpec.modelCases`) goes on with each step
  committed alone: a fold beside every step flushes so often that no merge
  ends early. Early ends need fanIn 3, flushShare 1, keys in a 64th.
- A change of `plan` moves the commits that `SeenMergesSpec` counts. To see
  them, print `zip run.commits run.beside` and run the spec program itself:
  `haskell-dev test` hides what a spec prints. A rule for runs that do not
  fit in a part moved 26 cases there, the same beside a long merge only, 3.
- The `writeStep` spec of `WriterSpec` (a flush with merges of one step
  between its steps) counts on folds of 50 keys being one block at 56
  bits, and on the order of `plan`: a change to either moves its steps.
  Its comment gives the arithmetic to redo.
- A width of 8 bytes is a second path in the C (`load8`, `store8`,
  `merge8`): a change to the coder needs its literal case at 64 bits beside
  the one at another width. Mutations of `merge8` that the specs catch: a
  start value for `last`, an end mark of 2^64 - 1, the rest copied without
  checks, a descent ignored in the common loop. Caught by
  `cbits/check/run.sh` only: a load at index `count`, a `memcpy` from a
  null pointer. Caught by nothing here: a pointer sum on a null pointer
  with a count of 0 (GCC does not report it; clang would).
- Mutations of a fold of several runs, each caught by one spec of
  `WriterSpec` only: the count given to the coder without the duplicates
  (the header `000136`), the slices given to the coder out of order (the
  run of 70,000 keys), all the groups written at the end (the points told
  before each piece).
- "Same bytes" after a change to the coder, the merge or the runs of a
  fold: the recipe is in `seen-set-benchmark.md`.
- The literals of `CoderSpec` are computed by hand in their comments. A
  block exactly full: 32,745 fingerprints of gap 0 (k = 0), or 4,094 of
  gap 99 (k = 7, codes of 8 bits).
