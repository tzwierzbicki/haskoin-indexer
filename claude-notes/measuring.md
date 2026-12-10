# Measuring

A timing or a measure of speed or allocation of the indexer: how to build
the program apart, keep runs comparable, and read what code allocates. The
release build is the one to time (`## Build and test` of `CLAUDE.md`).

- For a timing, compile a throwaway program apart: `stack exec -- ghc -O2
  -optc-O2 -threaded -XGHC2024 -isrc -Icbits -outputdir DIR prog.hs cbits/*.c`;
  `app/Main.hs` needs a stub `Paths_haskoin_indexer` (`version`). A release tree:
  `-package haskoin-indexer`, and for `vector` `-package-id` (`ghc-pkg field vector id`).
- Timings that read or write the drive drift slower run after run, also
  from a cool drive (whole builds: 475 to 777 s in 2 hours): run A B B A.
- On a processor of performance and efficiency cores, a run's threads land
  on either (a call: 28 or 33 ms): `taskset -c` to `/sys/devices/cpu_core/cpus`.
- The program and the benchmarks run with a time slice of 1 ms (`-C0.001`);
  measures before 2026-12-06 ran with 20 ms: compare under `+RTS -C0.02`.
  A running program's tick: `it_interval` of its timerfd, `/proc/PID/fdinfo`.
- What code allocates: `GHC.Conc.getAllocationCounter` of the thread, exact
  (`getRTSStats` counts at collections only); the heap by type: `+RTS -hT`.
