# The first build

What to know before work on the modules of `Haskoin.Indexer.Build`, on the
router kernel (`cbits/haskoin_indexer_route.*`, `Kernel/Route.hs`) or on
the benchmark `first-build`. The design is in `architecture.md`, "The first
build". The formats of the settled files have their own note.

## Using step 2

- `Build.Scan.scanToFiles settings folder chain doubts report`. The doubts
  are `survey.pairing.doubts`: a `ChainMap` does not hold them.
  `scanWithPlan` takes a plan of the caller, and `scanPart` scans some block
  files and writes no marker: both are for tests and measures.
- The plan is pure: `Build.ScanPlan.planScan` from a `Machine` (processors,
  memory, open files) and the map. `planMemory` says what a plan holds.
  `raiseOpenFiles` raises the soft limit of open files to the hard one.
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

- `Build.Txids.buildTxids settings`, or `buildTxidsWithPlan` with a plan of
  the caller. It needs the marker of step 2 and `txids.dat` only, and
  writes `INDEX/txids`, `INDEX/txids.keys` and `BUILD/txids/complete`.
- `deleteStarts` deletes `txids.dat` of step 2. Step 3 reads that file too:
  set it only when step 3 is complete.

## Using step 4

- `Build.Addresses.addressesToFiles settings folder report`. It needs the
  markers of steps 2, 3 and 5 for one tip, and writes `INDEX/addresses`,
  `INDEX/addresses.keys` and `BUILD/addresses/complete`.
- Step 5 writes `BUILD/txids/same-starts` for it, and its marker is
  version 2. `Build/Replaced.hs` reads the whole ids in the node's files.
- `bench/check/addresses_check.c` checks an address file against the files
  of steps 2 and 3 with no code of the indexer: its header says how.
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

## Measuring

- Benchmark `first-build BLOCKS INDEX [--step N] [--build F] [--memory S]
  [--delete-spends] [--files A-B] [--scanners N] [--readers N]
  [--in-memory N] [--buffer S] [--key-buckets N] [--ranges N]`. `--step 3`,
  `4` or `5` runs that step alone and cannot reach step 2. To run it
  again, delete only its marker, `complete` in `BUILD/spenders` or
  `BUILD/txids`. Never after `--delete-spends`: the step would delete its
  files and then miss its input. It shares `bench/Measure.hs` with
  `scan-chain`. Build it as `claude-notes/scanner.md` says, "Measuring".
- A run inside a memory limit reads a file from the pages that an earlier
  run outside the limit left: drop them first with `dd if=FILE
  iflag=nocache count=0`, which changes nothing in the file.
- Inside `systemd-run ... taskset -c 0-3`, the decryption of the drive
  runs outside the 4 cores: more tasks than cores look faster than they are.
- `haskell-dev build` does not compile the benchmarks.
- A number bound without `!` in an IO loop becomes a heap value. Find it
  with `ghc -ticky -ticky-allocd`, `+RTS -rFILE` and `-ddump-stg-final`.
- `/tmp` of the development machine is memory. The output of a run goes to
  a folder on a drive, and is deleted after the run.

## Not checked

- In step 3 with 24 tasks, the table of blocks took 35 seconds beside the
  tasks, and 5 seconds with 4 tasks. It does not limit the step today.

- Step 2 ran on the whole of mainnet with 24 cores and inside 4 cores and
  8 GB. Its peak on the small machine was 1 GB above what `planMemory`
  counts (memory of the collector): the plan does not count it yet.
- A hard limit of open files of 1,024, a budget too small for one scan,
  and a full drive in the middle of the step were not run.
