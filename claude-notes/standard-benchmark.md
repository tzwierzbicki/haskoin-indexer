# The standard benchmark

Is a build faster or slower than another: `bench/standard.py`, its modules
in `bench/standard_parts/`, and the program `bench/ServeIndex.hs`. The head
of `standard.py` has the commands; `docs/design/tests.md`, "The standard
benchmark", says what is measured, why, and the noise. A timing of
something else: `measuring.md`.

## Use

- `python3 -I bench/standard.py build .` (2 minutes), then `run NAME`. Start
  the run detached, with no agent that waits for it: 12 minutes.
- An area alone takes 1 to 4 minutes (`--area`). For a change near the
  limits: `versus OLD NEW --area AREA`, which runs A B B A.
- Before a run: `powerprofilesctl get` must say `performance`. In `power-saver`
  the laptop is half as fast, and the run says so only in its report, after
  its 12 minutes. The runs kept so far were made in `performance`.
- Read the line on the yardstick first: when the pinned program moved, the
  machine did, and the figures of the build say nothing.
- Under load, look at the processor time, the bytes allocated and the reads
  of a request before the speed: they move less between two runs.

## Traps

- The resident memory of a server settles at 210, 260 or 340 MiB when it
  starts, for the same work: judge its memory on the live data, which
  agree within 0.1 % (`design.SERVER`).
- Files of `/dev/shm` refuse `RWF_NOWAIT` (`preadv2`: "Operation not
  supported"), so each read "from the page cache first" costs two calls
  there, and a server of an index in `/dev/shm` answers 5 to 12 % less.
  The served index is on the drive, in the page cache.
- The first build and `scan-chain` read whole block files with `O_DIRECT`:
  from the drive, cached or not (21 GB for mainnet to block 300,000). The
  files of testnet4 and of the scan are copied into memory first, and those
  of the mainnet build are not: they do not fit beside its output, over
  9.7 GB.
- The first scan of a run used 21 to 30 s of the processor, not 16.5, and the
  map of mainnet up to 2.2 s, not 0.95: 14 GB of other files in the page cache
  left no free memory in pieces of 2 MiB (`/proc/buddyinfo`). A part that
  reads that much ends with `machine.drop`.
- `cat FILES > /dev/null` is no proof of a warm cache (`splice`):
  `machine.warm` reads into memory.
- `/health` is 200 only for a node that is well and a new best block:
  `ServeIndex.wellNode` makes both up, at a fixed time.
- A single route that jumps alone: the same bytes allocated mean the same
  work. Two routes swing by nature (`design.OWN_LIMITS`), on several cores
  only: a server on 1 core (`machine.Server`, cores `"1"`) repeats within 4 %,
  `+RTS -N1` on 4 cores does not. More repeats help little; the fastest answer
  (`min` of `latency ms` in `raw` of `run.json`) moves by 5 % at most.
- `/proc/PID/stat` counts the processor time in ticks of 10 ms: enough for
  a step of a build, not for a route. The lines of `serve-index` are exact,
  with the bytes allocated, since a collection comes before each.

- The area `cold` comes last on the server, since it takes the files of
  the node and of the index out of memory (`Server.drop_files`): a load
  after it would read the drive. Its processor time and its KiB read from
  the drive move less than its speed; `design.DRIVE` is the drive alone.
- A cold load asks few requests: with more, one reads the pages that
  another one left in memory (the ids of testnet4 are 44,000 pages, and
  250 requests `tx100` ask 25,000 of them).

## The first sync of wallet mode (`--area wallet`)

- `prepare-wallet` once, then `run` or `versus` with `--area wallet`. An old
  commit: `build COMMIT --area wallet` compiles the indexer alone, with no
  overlay (`f5048f5`, whose library `ServeIndex.hs` does not fit).
- The end of a sync is the first answer about an address, not `/health`:
  before `c89d6c1`, `/health` failed for a node with no peer, and stayed
  503 for good. The program's line "has the node's chain" comes up to half a
  second late.
- A merge of the seen set runs beside the folds, so the number in a name
  `seen-0-N` may move by one between syncs: `wallet.contents` names files by
  kind and order, and leaves out `index-id` (random) and `manifest`.
- A new format of a file shows as "differ" between builds (`blocks.dat` from
  `f5048f5` to `11c2da6`: one more column): read the answers then.
- `write_bytes` of `/proc/PID/io` counts pages that never reach the drive,
  as their file is deleted first (`cancelled_write_bytes`): 890 of 1,166 MB
  here. The report gives the difference; `given to write` of `raw` in
  `run.json`, the same number at each sync, shows a change of the program.
- The node has `networkactive=0`, `connect=0` and a huge `maxtipage`: without
  the last one, the indexer waits for the end of a first download.

## Change

- What is measured is `design.py`. A change there, but of the limits, needs
  a higher `STANDARD`, and the older builds run again.
- The frozen things (pools, routes, cores, load tool, pinned program) are in
  the data folder, made by `prepare`. `prepare --again` makes them anew, and
  the runs before cannot be compared with those after.
- A commit where `ServeIndex.hs` does not compile needs a copy adapted to it:
  `overlays/COMMIT/bench/ServeIndex.hs` of the data folder (`ba10184` has
  one). `build` also gives an old `Follow.hs` the digits of the current one
  (`builds.FINER`): it printed the time of a block to the millisecond. An exported commit without the benchmark gets its entry of
  `package.yaml` from the current one.
