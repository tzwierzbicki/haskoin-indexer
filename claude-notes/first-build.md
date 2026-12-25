# The first build

What to know before work on the modules of `Haskoin.Indexer.Build`, on the
router kernel (`cbits/haskoin_indexer_route.*`, `Kernel/Route.hs`) or on
the benchmark `first-build`. The design is in `docs/design/first-build.md`, "The first
build". The formats of the settled files have their own note.

## Using the whole build

- `Build.FirstBuild.firstBuild settings folder tell`, with `settingsFor
  folders` changed. It reads the machine once (`Build.Machine`) and gives
  each step `Build.Step.Settings {folders, machine}`. The states of the
  folders and what a start does with each: `docs/design/first-build.md`, "The build
  as one run".
- The specs drive it through `Runs.hs`: `wholeBuild`, `stoppedAt` (throws
  from the callback at a matching event), `milestones`, `worked`, the
  matchers `startOf`, `firstPartOf`, `endOf`, `releaseOf`, and `holding`
  and `grownAt` for a process that holds memory before or during a build.
- A new check of a step's inputs goes before `Step.startOver`, which deletes
  the manifest and the later markers, or a stuck build follows.
- A marker codec uses `Build.Marker` (`markerBytes`, `markerFields`).
  Its header says when the version in its first line changes.
- A large temporary file is read past the cache by `Drive.withPartReader`
  and `readPart`, which gives where the bytes are; plans count its memory
  with `partReaderMemory`. `txs.dat` and `blocks.dat` go through the cache.

## Using step 2

- `Build.Scan.scanToFiles settings folder chain doubts report`. The doubts
  are `survey.pairing.doubts`: a `ChainMap` does not hold them.
  `scanWithPlan` takes a plan of the caller, and `scanPart` scans some block
  files and writes no marker: both are for tests and measures.
- The plan is pure: `Build.ScanPlan.planScan` from a `Machine` (processors,
  memory, open files) and the map. `planMemory` says what a plan holds.
  `Node.OpenFiles.raiseOpenFiles` raises the soft limit of open files.
- The files are in `Build/ScanFiles.hs`: `txs.dat`, `ids.dat` and
  `undo-groups.dat` in the index folder; under `BUILD/scan` the flat files
  `txids.dat` and `totals.dat`, the folders `spends`, `fundings`,
  `histories`, and `complete` (records and bytes of each bucket file).
- A later step takes the size of a bucket from the marker, never from the
  plan: all the records of one address are in one bucket, and some buckets
  are 20 times the median.
- Bucket files are chunks (`cbits/haskoin_indexer_chunk.h`, `Build/BucketRecords.hs`).
  A test changes their records with `overwriteRecords` or `changeRecords` of
  `Runs.hs`, as the marker has their bytes. Only the plan `inOrder` gives a
  size to pin: files by number, blocks of a file by height.

## Using step 3

- `Build.Spenders.spendersToFiles settings folder tree pairing report`. It
  takes the tree, not a chain: it works on the chain of the marker of step
  2 (`Build.Tip.markedChain`), never on the best chain of the moment.
- It writes `INDEX/blocks.dat`, `INDEX/spenders.dat`, and under
  `BUILD/spenders` the bits `unspent` (layout in `Build/SpendersFiles.hs`)
  and the marker `complete`. `Build/SpendJoin.hs` is the slow reference of
  the kernel `Kernel/Spend.hs`.
- The specs of the steps share `test/Haskoin/Indexer/Build/Runs.hs`
  (`scanned`, `spent`). Its plan `plain` has ranges 0, 100,
  200: the regtest chain of 128 blocks has an empty range past its end.

## Using step 5

- `Build.Txids.buildTxids settings report`, or `buildTxidsWithPlan` with a
  plan of the caller. It needs the marker of step 2 and `txids.dat` only,
  and writes `INDEX/txids`, `INDEX/txids.keys` and `BUILD/id-file/complete`.

## Using step 4

- `Build.Addresses.addressesToFiles settings folder report`. It needs the
  markers of steps 2, 3 and 5 for one tip, and writes `INDEX/addresses`,
  `INDEX/addresses.keys` and `BUILD/address-file/complete`.
- Step 5 writes `BUILD/id-file/same-starts` for it (`Build/Replaced.hs`).
- `bench/check/addresses_check.c` checks an address file against the files
  of steps 2 and 3 with no code of the indexer: its header says how.
- `bench/check/totals_check.c` checks the unspent outputs of an index
  against `gettxoutsetinfo none HEIGHT`, by `CustomAppend` of Bitcoin Core
  32.1. Bitcoin Cash: `--cash`, and with no `coinstatsindex` on the node,
  a build at `--best` of its best block, the only height it gives.

## Traps

- `unix` 2.8.8.0 has no `pwrite`: each scan has a descriptor of its own for
  a flat file, and does `fdSeek` then `fdWriteBuf`.
- `Build.PartsFile.writePart` starts the writes to the drive early on purpose:
  without it, the last sync takes the time that its checksum saves.
- `fallocate` takes real space: a run of a part of the chain still holds
  the whole of `txs.dat`, `ids.dat` and `txids.dat`, 72 GB on mainnet.
- No folder of a step has the name of a file of the index: they can share one.

## Measuring

- Benchmark `first-build BLOCKS INDEX [--build F] [--memory S] [--best
  HASH]` builds to 100 blocks below HASH (`--unsettled 0`: to HASH);
  `--step N` runs one step alone, again once its marker `complete` under
  `BUILD` is deleted. Build it as `claude-notes/scanner.md`, "Measuring".
- Before a timed run: `sync`, then `posix_fadvise(DONTNEED)` on each file
  (`os.posix_fadvise` of Python); `dd iflag=nocache count=0` changes
  nothing. Inside `taskset -c 0-3` the decryption of the drive runs
  outside the 4 cores: more tasks than cores look faster than they are.
- The bench resets the peak at each step: the peak of the build is the
  largest `step N: peak` line, not that of `/usr/bin/time -v`. The room at
  the peak: `statvfs` of the drive each second, less its first sample. The
  budget and the plan come first, but a file gets them at the end: use a pty.
- Compare with a program from before 2026-12-25 with `--memory` given: under
  a `MemoryMax` its own budget lacks what the map left in the page cache.
- A step starts with what the steps before left (about 1 GB inside 4 cores
  on mainnet): `FirstBuild.stepMemory` takes it out but leaves step 4 its
  largest bucket. Hence one arena (`cbits/haskoin_indexer_memory.h`).
- A number bound without `!` in an IO loop becomes a heap value. Find it
  with `ghc -ticky -ticky-allocd`, `+RTS -rFILE` and `-ddump-stg-final`.
- `/tmp` is tmpfs, which takes `O_DIRECT` unaligned: runs and tests of the
  reads past the cache need `TMPDIR` on a drive (`cbits/check/run.sh`).
- The cores of a build: `--build-cores N`, and `/proc/PID/stat` sampled
  every 0.5 s. A kernel called `safe` runs beside the runtime's N cores:
  bound how many run at once, as `Txids.sortGroup` does.

## Not checked

- A hard limit of 1,024 open files was run on the specs only. A budget too
  small for one scan was run for a minute of step 2, and no full drive.
