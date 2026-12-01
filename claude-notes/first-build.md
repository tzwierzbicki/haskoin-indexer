# The first build

What to know before work on the modules of `Haskoin.Indexer.Build`, on the
router kernel (`cbits/haskoin_indexer_route.*`, `Kernel/Route.hs`) or on
the benchmark `first-build`. The design is in `architecture.md`, "The first
build". The formats of the settled files have their own note.

## Using the whole build

- `Build.FirstBuild.firstBuild settings folder tell`, with `settingsFor
  folders` changed. It reads the machine once (`Build.Machine`) and gives
  each step `Build.Step.Settings {folders, machine}`. The states of the
  folders and what a start does with each: `architecture.md`, "The build
  as one run".
- The specs drive it through `Runs.hs`: `wholeBuild`, `stoppedAt` (throws
  from the callback at a matching event), `milestones`, `worked`, the
  matchers `startOf`, `firstPartOf`, `endOf`, `releaseOf`, and `holding`
  and `grownAt` for a process that holds memory before or during a build.
- A step checks its inputs before `Step.startOver`, which deletes the
  manifest and the markers of the later steps first. A new input check
  goes before that call, or a stuck build follows.
- A marker codec uses `Build.Marker` (`markerBytes`, `markerFields`). A
  change of layout or of meaning bumps the version in its first line.

## Using step 2

- `Build.Scan.scanToFiles settings folder chain doubts report`. The doubts
  are `survey.pairing.doubts`: a `ChainMap` does not hold them.
  `scanWithPlan` takes a plan of the caller, and `scanPart` scans some block
  files and writes no marker: both are for tests and measures.
- The plan is pure: `Build.ScanPlan.planScan` from a `Machine` (processors,
  memory, open files) and the map. `planMemory` says what a plan holds.
  `Build.Machine.raiseOpenFiles` raises the soft limit of open files.
- The files and their records are in `Build/ScanFiles.hs`: `txs.dat` in the
  index folder, and under `BUILD/scan` the flat files `txids.dat` and
  `totals.dat`, the folders `spends`, `fundings`, `histories`, and the
  marker `complete`, which holds the count of records of each bucket file.
- A later step takes the size of a bucket from the marker, never from the
  plan: all the records of one address are in one bucket, and some buckets
  are 20 times the median.

## Using step 3

- `Build.Spenders.spendersToFiles settings folder tree pairing report`. It
  takes the tree, not a chain: it works on the chain of the marker of step
  2 (`Build.Tip.markedChain`), never on the best chain of the moment.
- It writes `INDEX/blocks.dat`, `INDEX/spenders.dat`, and under
  `BUILD/spenders` the bits `unspent` (layout in `Build/SpendersFiles.hs`)
  and the marker `complete`. `Build/SpendJoin.hs` is the slow reference of
  the kernel `Kernel/Spend.hs`.
- The specs of the steps share `test/Haskoin/Indexer/Build/Runs.hs`
  (`scanned`, `spent`, `overwriteAt`). Its plan `plain` has ranges 0, 100,
  200: the regtest chain of 128 blocks has an empty range past its end.
- A new kernel needs its line under `c-sources` in `package.yaml`.

## Using step 5

- `Build.Txids.buildTxids settings report`, or `buildTxidsWithPlan` with a
  plan of the caller. It needs the marker of step 2 and `txids.dat` only,
  and writes `INDEX/txids`, `INDEX/txids.keys` and `BUILD/id-file/complete`.
- Only the whole build deletes the files of step 2, by `Scan.releaseParts`,
  which records the deletion in the marker of step 2 first.

## Using step 4

- `Build.Addresses.addressesToFiles settings folder report`. It needs the
  markers of steps 2, 3 and 5 for one tip, and writes `INDEX/addresses`,
  `INDEX/addresses.keys` and `BUILD/address-file/complete`.
- Step 5 writes `BUILD/id-file/same-starts` for it, and its marker is
  version 2. `Build/Replaced.hs` reads the whole ids in the node's files.
- `bench/check/addresses_check.c` checks an address file against the files
  of steps 2 and 3 with no code of the indexer: its header says how.
- `bench/check/totals_check.c` checks the unspent outputs of an index
  against `gettxoutsetinfo none HEIGHT` of the node, by the rules of
  `index/coinstatsindex.cpp` (`CustomAppend`) of Bitcoin Core 32.1.
- `Build/Tasks.hs` holds what the steps share: threads, and a `Room` of
  memory that tasks take from.

## Traps

- `unix` 2.8.8.0 has no `pwrite`: each scan has a descriptor of its own for
  a flat file, and does `fdSeek` then `fdWriteBuf`.
- `fallocate` takes real space: a run of a part of the chain still holds
  the whole of `txs.dat` and `txids.dat`, 24 GB on mainnet.
- The messages of `describeFailure` are what the user reads when a build
  stops. The tests pin them, and their wording is the maintainer's.
- The marker names the chain by its tip only: a run with another plan and
  the same tip does nothing.
- A folder of a step under `BUILD` must not have the name of a file of the
  index: the bench and the tests use one folder for both.

## Measuring

- Benchmark `first-build BLOCKS INDEX [--build F] [--memory S] [--keep]
  [--unsettled N]` runs the whole build; `--step N` runs one step alone,
  which deletes nothing of the steps before it. `--files A-B` and the
  numbers of the plan are for `--step 2`. To run a step alone again,
  delete only its marker, `complete` in its folder under `BUILD`. Build
  it as `claude-notes/scanner.md` says, "Measuring".
- Inside `systemd-run ... taskset -c 0-3`: drop the pages of the files
  first (`dd if=FILE iflag=nocache count=0` changes nothing in them), and
  the decryption of the drive runs outside the 4 cores, so more tasks than
  cores look faster than they are.
- The bench resets the peak at each step: the peak of the build is the
  largest `step N: peak` line, not the maximum of `/usr/bin/time -v`.
- A step starts with what the steps before left: about 1 GB inside 4
  cores on mainnet, with an arena for each thread. `FirstBuild.stepMemory`
  takes it out but leaves step 4 its largest bucket. `malloc_trim` never
  shrinks the arena of a thread: one arena (`cbits/haskoin_indexer_memory.h`).
- A number bound without `!` in an IO loop becomes a heap value. Find it
  with `ghc -ticky -ticky-allocd`, `+RTS -rFILE` and `-ddump-stg-final`.
- `/tmp` is memory: the output of a run goes to a drive, deleted after.
- The cores of a build: `--build-cores N`, and `/proc/PID/stat` sampled
  every 0.5 s. A kernel called `safe` runs beside the runtime's N cores:
  bound how many run at once, as `Txids.sortGroup` does.

## Not checked

- A hard limit of 1,024 open files was run on the specs only. A budget
  too small for one scan and a full drive inside a step were not run.
