# Measuring

A timing or a measure of speed or allocation of the indexer: how to build
the program apart, keep runs comparable, and read what code allocates. The
release build is the one to time (`## Build and test` of `CLAUDE.md`).

- For a timing, compile a throwaway program apart: `stack exec -- ghc -O2
  -optc-O2 -threaded -XGHC2024 -isrc -Icbits -outputdir DIR prog.hs cbits/*.c`;
  a module that imports `Paths_haskoin_indexer` (`Options`, `Run.Whole`,
  `Run.Wallet`) needs a stub of it (`version`). A release tree:
  `-package haskoin-indexer`, and for `vector` `-package-id` (`ghc-pkg field vector id`).
- A timer of a pure function: GHC shares a call with the same arguments
  across the loop (0.011 µs a block, or 0). Give the timed action the
  number of its iteration, and `-fno-full-laziness -fno-cse`. Caches
  emptied: write 256 MB between two calls.
- Timings that read or write the drive drift slower run after run, also
  from a cool drive (whole builds: 475 to 777 s in 2 hours): run A B B A.
  One whole build just after the user's `fstrim` (root), drive at 45 °C,
  compares with another such run: 475 s at 40249c2, 488.5 s at 5a066b2.
- Before each whole build of mainnet, which writes 330 GB, trim the drive:
  `sudo -n /usr/local/sbin/trim-as-root` (maintainer's machine only, no
  argument, 42 s or more). Never during a timed run: take the lock of the runs.
- A first build with no `--memory` plans with half of the memory that is free
  then, so its peak and its speed change from run to run (13.8 and 15.5 GiB
  on 2026-12-25): compare two programs with the same `--memory`.
- The room of a first build at its peak: add the sizes of the files (the index
  and the bucket files of step 4). Samples of the free room every 3 s missed
  the end of a step by 3 GB.
- Whole builds and whole wallet syncs of mainnet, with their memory and the
  checksums of their files: `whole.py`; a sync from a kept index: `stretch.py`,
  in `where-time-goes-syncs/tools` of the maintainer's benchmark reports. From
  block 875,000 it repeats within 1 %, from 850,000 only within 7 %.
- On a processor of performance and efficiency cores, a run's threads land
  on either (a call: 28 or 33 ms): `taskset -c` to `/sys/devices/cpu_core/cpus`.
- The program and the benchmarks run with a time slice of 1 ms (`-C0.001`);
  measures before 2026-12-06 ran with 20 ms: compare under `+RTS -C0.02`.
  Since 2026-12-24 also with `-n256k`: `+RTS -n4m` compares with one before.
  A running program's tick: `it_interval` of its timerfd, `/proc/PID/fdinfo`.
- What code allocates: `GHC.Conc.getAllocationCounter` of the thread, exact
  (`getRTSStats` counts at collections only); the heap by type: `+RTS -hT`.
- Wallet mode, first sync: a stretch of late blocks (857,000 to 899,000)
  says less than it seems. It holds no flush of the base of the seen set
  (10 to 85 s each in the thread of the steps, 13 % of a whole sync), and
  the node serves its blocks partly from the cache of the system (0.75 ms
  a block against 3.2 ms from the drive). 8 connections gained 9 % there
  and 1 % on a whole sync. Judge a change of the readers or of the window
  on a whole sync with the timers, by region of the chain.
- Wallet mode, memory of a whole first sync: the largest resident memory
  moved from 852 to 950 MB between two runs of the same code, and to 976 MB
  inside 4 processors (2026-12-12). One run cannot show a change of memory
  under 100 MB: run each build twice, or compare the samples of the run.
- An index of testnet4 to time answers: one of an older format does not
  open ("wrong line spenders"). Build one in a folder of the task with the
  release program, `--net btctest4 --node ~/.bitcoin --dir DIR` (11 s,
  node stopped), and stop it once it says "Serving".
- The cost of a middleware alone: run it in a throwaway over the bytes of
  an answer and drain its stream, one case a process. zlib took 35 to 40
  µs an answer of 1 KiB in a process of its own (as in the server), 8 µs
  after another compressor ran in the same process.
- Light answers a second on 4 cores follow the bytes allocated an answer:
  420 bytes more (of a middleware) took 2 % of `/health`. A middleware
  written with two arguments, returning a function, allocated 280 bytes
  more than with three (`Web.Compress.compressed`).
- One answer with no server and no network: a throwaway that calls
  `Web.Application.application` with a `defaultRequest` and a `Source` of
  made values, and reads `getAllocationCounter` and the clock around
  200,000 calls, pinned to one core: the same bytes run after run.
- Bytes allocated an answer of the running program: a life with `+RTS -s`
  and N requests, less a life with none, over N (within 2 bytes at
  100,000). Run each case on both builds in turn: a block that the node
  gets between the two sides changes the answers, and `/health` to 503.
- Resident memory that rises under a load with the same live data: read
  `(N MiB lost due to fragmentation)` of `+RTS -s`. A pinned buffer of
  3 kB or more taken for each answer (`allocaBytes`, a builder's buffer)
  causes it; `+RTS -F1.2` as a probe brings the memory back if it is that.
- System time that rises when a C library takes and frees 128 kB or more
  for each answer: glibc trims its arena and faults the pages in again
  (minor faults: field 10 of `/proc/PID/stat`). Probe:
  `MALLOC_TRIM_THRESHOLD_=134217728`, which makes blocks over 128 kB worse.
- The table of `ab.py` marks only the rows that have a noise figure: read
  the rows `resident MiB` yourself. A server lives through the workloads
  of a series: its memory under one is what the one before left.
- A copy of a release tree built with another `stack.yaml` keeps the old
  program beside the new one under `.stack-work/install/`: delete the old
  folder, or a glob of the path takes either.
- With 1 client, 2 to 4 % of the answers take 0.2 ms in place of 0.05:
  they come at the rhythm of the minor collections. `+RTS -qg` tells the
  start of the parallel collector from another wait. Which requests meet
  them changes with the build, both ways: compare means, not 99th centiles.
- What holds the memory of a run, with no profiling build: the release
  program with `+RTS -hT -i5 -SFILE -RTS` (run from a scratch folder: the
  `.hp` goes to the current one; its times are processor seconds). Live data
  of `-S` counts a pinned block whole: queued 33-byte ZeroMQ bodies held 2 kB each.
- A peak of resident memory that the live data do not explain: `LazyFree` of
  `/proc/PID/smaps_rollup` is memory that the runtime gave back (150 MiB of a
  first sync); `+RTS --disable-delayed-os-memory-return` shows the rest. Heap,
  live data and memory returned at each collection: the event log, `+RTS -l-ag`.
- Wallet mode behind its own downloading node (step P) in 4 minutes:
  testnet4, `--node-data DIR --bitcoind ~/.local/bin/bitcoind`, and
  `[testnet4]` `connect=127.0.0.1:48333` in `DIR/bitcoin.conf`. Compare its
  peak with `--node ~/.bitcoin` (292 MB on 2026-12-14).
- Where the time of a request goes, by function, library, step and call:
  GHC keeps its stack at `rbp`, so `perf` shows no Haskell callers. The
  profiler `tools/` of `where-time-goes/`, in the maintainer's folder of
  benchmark reports, walks it: its `README.md` says how to run it.
- `sudo -n /usr/local/sbin/profile-as-root WHAT PID SECONDS`, on the maintainer's
  machine only, for a process of the user and 60 s at most. To its output: `cpu`
  (perf.data), `counters` (text), `calls`, `waits`, `drive` (JSON). It takes 0.5
  to 1.2 s to start: the load must outlast it. Source: `where-time-goes/as-root/`.
- `fstat` calls counted over a request: `Node.OpenFiles` also sweeps up to 32
  kept files 16 times a second, so the count varies with time and with the
  files open. Only the readers in Haskell ask one for each record: a settled
  transaction in memory, read by the fetch kernel, asks none.
