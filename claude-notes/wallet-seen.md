# The seen set of wallet mode

What to know before work on the modules of `Haskoin.Indexer.Wallet.Seen`,
the coder in C (`cbits/haskoin_indexer_seen.*`) or the benchmark
`seen-set`. The C header gives the format of a block, `State` the
manifest and the plan of merges, and `architecture.md`, "The seen set",
says why.

## Using the modules

- A change is three parts: `writeFold` or `writeStep` writes, the caller
  commits the state (`commitAlone` in the tests and the benchmark), then
  `applyChange` deletes. Never delete before the commit.
- After each fold, call `writeStep` until it gives `Nothing`, or a few
  times only: a merge of several steps goes on at the next call.
- A step written in another thread: `Store.writeSeenStep`, then
  `commitSeenStep` on the current store, which refuses a step planned at
  another commit (`StoreSpec.withWrittenStep`). The worker of the follower
  does so (`Follow.SeenMerges`); a fold between takes the step's file name.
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
- A fixture that reaches merges of every kind: model `plan` and the folds
  in a script, and search policies and ranges (how `mergingSettings` and
  `mergingRanges` of `FollowerRun` were found: fanIn 3, part 3 blocks).
- The `writeStep` spec of `WriterSpec` (a flush with merges of one step
  between its steps) counts on folds of 50 keys being one block at 56
  bits, and on the order of `plan`: a change to either moves its steps.
  Its comment gives the arithmetic to redo.
- The literals of `CoderSpec` are computed by hand in their comments. A
  block exactly full: 32,745 fingerprints of gap 0 (k = 0), or 4,094 of
  gap 99 (k = 7, codes of 8 bits).

## The benchmark

- `seen-set keys BLOCKS INDEX | seen-set build FOLDER`: two programs, so
  that the memory of `build` is the seen set's alone. Run each in its own
  `systemd-run --scope`; a scope passes the pipe through.
- `keys` needs the undo data: the kernel refuses a block of several
  transactions without it. It reads the whole blocks folder (836 GB on
  Bitcoin).
- State kept from fold to fold, chunk to chunk or block to block must be
  a record of strict fields or an unboxed vector, forced as it is made:
  a tuple, a lazy list or a lazy field holds the bytes it is computed
  from. Three kills on mainnet came from this (writer, check, batch).
- `check` walks the address file of the index: a record is its key, a
  variable-length count of the bytes after it, then those bytes, so a walk
  needs no decoder of records (`Files.Vlq.vlqAt`).
- Run `build` with `+RTS -N4`: with all 24 cores the runtime alone takes
  some 40 MB more. Its resident memory is 3 to 7 times its live heap
  (40 MB on Bitcoin, 279 MB resident): `+RTS -s` shows the fragmentation.
  `largest live data` is sampled at major collections and misses peaks.
- Before a run on the whole chain, run it short (`build` from `keys
  --to`, `check --walk --probes --checks`) under the same limit.
- A whole check of Bitcoin takes 10 to 11 minutes (walk 430 to 470 s,
  2·10⁹ probes 215 to 245 s): in holds of 10 minutes, run it twice,
  `--probes 4096` (the walk), then `--walk 0 --checks 1 --probes 2000000000`.
- Several settings share one read of the blocks: `keys ... | tee FIFO1
  FIFO2 | build A`, with `build B < FIFO1` and `build C < FIFO2` started
  first (`mkfifo`). The slowest builder sets the pace of all: compare them
  by `busy`, not by `elapsed`.
- A builder killed by its limit kills `tee`, and the others then end
  early as if the chain ended. Raise a limit while it runs: `systemctl
  --user set-property --runtime SCOPE MemoryMax=1G`, the scope from
  `/proc/PID/cgroup`.
- The writes when following: `keys --from` the last 365 folds into a copy
  of a whole set (`cp -al`): its files are never written again, so the
  copy costs no room until a merge.
