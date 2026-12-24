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
- `cat FILES > /dev/null` is no proof of a warm cache (`splice`):
  `machine.warm` reads into memory.
- `/health` is 200 only for a node that is well and a new best block:
  `ServeIndex.wellNode` makes both up, at a fixed time.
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
