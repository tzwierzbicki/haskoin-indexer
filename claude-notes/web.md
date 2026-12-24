# The routes and the program

What to know before work on the modules of `Haskoin.Indexer.Web`, the
program (`app/`, `Haskoin.Indexer.Run`), `Haskoin.Indexer.Follow.Loop`, the scripts `store_*`
and `load_report.py` of `bench/check/`, or `bench/http_load.py`. The
design and the results are in `docs/design/`: decisions 1, 4, 6 and
8 (`decisions.md`), `http.md` with "Against haskoin-store", and "The calls
of the program" in `following-the-chain.md`. A trial of `hw`: `hw.md`. The
comparison of the trial `store-compare`: `compare.md`.

## haskoin-store as the reference

- The router of Haskoin Store 3 is `application` of warpy-server
  (`src/Warpy/Server.hs`, commit pinned by the store), with the settings
  of `warpyApp` in `Haskoin/Store/Web.hs`; its errors are `ApiError` and
  `encodeError` of haskoin-core (`Haskoin/Store/Api/Errors.hs`).
- The store's record of its refusals: `test/data/wire/*.txt` of the store,
  made by `wireTest` of its `IntegrationSpec`. `test/data/store-wire/` keeps
  the records (request line, then its answer line) whose path, empty
  segments left out, matches a route of `Web.Routes`, query ignored; keep
  the header, with the new commit (`Web.StoreWireSpec` says what `*` is).
- Compression: the header of `Warpy.Compression` has the rules (source:
  `../warpy-server`, at the commit of `stack.yaml`), its
  `CompressionSpec.hs` and the store's `askEncoded` the cases. Its
  coder makes our zstd; our gzip is a kernel of our own (`compression.md`).
- A built Haskoin Store 3.0.0 is in the pod images of haskoin-store
  (`--entrypoint /bin/haskoin-store`, `compare.md`): it compresses for the
  loopback too. Store 2.0.0, of the timings below, is in
  `localhost/hw-regtest-services`; it ignores SIGTERM: `podman kill`.

## Measures

- `answers BLOCKS INDEX show-wallet 5000 500 22` prints the wallet of the
  library's measures; `bench/http_load.py` asks it over HTTP, with curl's
  time of each request (the 4 to 5 ms of curl's start left out).
- A field of a transaction's JSON is in `Web.Json` and in `cbits/haskoin_indexer_json.c`
  (its `_ROOM` bounds too). `KernelTxs.kernelJson` tests the C alone.
- An answer is encoded inside its turn (`ok` in `reply` of `Application`), not
  lazily by Warp after it: 200 blocks at once took 7 GB, and errors no log line.
- Memory that grows under small requests, in `[heap]`: the 16 KiB blocks
  of the recv of Hackage, not of `vendor/`, wait for a major collection:
  an `LD_PRELOAD` counter of `malloc(16384)` and `+RTS -S` show it.
- The program folds into its index once its tip layer holds 244 blocks:
  to time HTTP on a shared index, serve `application` with `fixedSource`
  of `layerAnswers (noNode ...)` over `settledLayers` of `withIndex`,
  under Warp, in a throwaway program: it writes nothing.

## Timing against haskoin-store

- `store_timing.py` times the servers (`--server NAME URL` each, the first
  the reference) on real data, or on a WORK of `store-compare --keep`
  with `--depth 0`. `--publish WALLET` spends 90 coins: mine between runs.
- Store 3 on testnet4 for a benchmark: the flake's programs from testbed's
  volume (paths in `~/.cache/testbed/flakes/*`), Valkey and the store in one
  busybox container (`Trial.Servers.storeGroup` gives the options). Its
  bootstrap from the node's files took 2 minutes to 4.2 GB (2026-12-21).
- Rootless podman has no cpuset controller: `taskset -c CPUS podman run`
  (inherited), limit with `--memory M --memory-swap M`.
- `store_timing.py` has no time limit and prints a case when it ends.

## Load against haskoin-store

- `store_suite.py` runs every step of the comparison: `--dry-run`, then
  `--quick` (15 minutes on testnet4, two servers), then the full run. The
  same command resumes after a stop. Bytes: `files/WORKLOAD-SERVER-once.csv`.
- Its pools need 100 addresses of 1 to 1,000 transactions, paid 100
  blocks or more below the best: a chain of `store-compare` had 12.
  There, run `store_timing.py` alone.
- Beside another project's builds, `store_load.py` waits up to 30 minutes
  a run: `--max-other 100 --max-load 1000` let the quick trial run.
- The indexer compresses nothing for a loopback client: measure it from
  another address of this machine to 127.0.0.1 (`store_load.py --source`).
  `--encoding gzip|zstd` of the three tools; the sizes of each coding are
  files of their own (`files/WORKLOAD-SERVER-CODING.tsv`).
- A knee past as many clients as cores, even on `/health`: time-manager
  0.3 in the binary (`strings` shows it), or a `registerDelay` a request.
- haskoin-store answers 429 in 0.1 ms past about 112 long requests at
  once: such a point gives no capacity. It loads the node's mempool in
  its first minute: until then its balances differ from the indexer's.
- The runtime hands a waiting thread to an idle core, never a held one
  (`connectionsInTurn`, `startApart` of `Web.Gate`; `-qm` stops all moves). Light
  requests beside pages wait for a slice (`+RTS -C`; `-V` alone does nothing).
  Waits: `+RTS -l`; reads: `syscr` of `/proc/PID/io`; `/proc/PID/task/*/sched`.
- `ptrace_scope` is 1 and `perf_event_paranoid` 4: no perf, and strace only of
  a child: `strace -f -c`. After a new Warp, `/health` must make ~0 `poll`.

## The gate

- The p99 of the sync is that of its heavy requests. When the light ones
  run at once, it rises, and the mean, clients / answers a second, stays.
- A held thread woken on a busy core waits for the slice to end: the question
  that gives a turn starts the next one (`leaving`). A test of the cores takes
  a `freeCore` first: the marks of `Cores` are those of the whole process.
- `killThread` returns before the stopped thread runs its handlers: a
  test that stops a question in the gate then waits for its counts
  (`waitAdmitted` of `GateSpec`).
- To measure bounds of the gate, read the bound from the environment in a
  throwaway tree (`unsafePerformIO (lookupEnv ...)` in `newGate`).
- A bound of the gate is judged in the mix too (`store_load.py --mixed
  light 12666 2,8`, `heavytxs`): on 4 cores, 3 or 4 pages of 200,000 at
  once starved the light requests, where the closed loops liked 4. Pages
  of 5,000 (`limit=5000` in a copy of `heavytxs.tsv`) did not.

## The JSON of the answers

- A literal of a `Builder` (`OverloadedStrings`) writes one byte at a
  time: `lit` (`byteString` of a `ByteString`) in `Web.Json` wrote objects
  2.4 times as fast, and `char7` a list of hashes 3.7 times.
- A property of `JsonSpec` whose values hold lists of lists made with
  `listOf` took 134 s: `fewOf` of `StoreValues` bounds each list to 6.
- `/health` is `Health` of haskoin-core's `Haskoin.Store.Data`: build each
  check with its judge (`nodeCheck`, `blocksCheck`, `mempoolCheck`), its text
  with `worded`; the healthy text is ours (`reportOf`). A mode adds a
  `Course` for `followChecks`, or an `OtherDetail` (a `Value`: sorted keys).
- The route writes it with `healthJson` of `Web.Json`, not core's encoder:
  a new field or check type of haskoin-core goes there too. `JsonSpec`
  (`healthReportOf`, `checkOf` of `StoreValues`) and `WebSpec` compare both.
- An answer that the client must see as its error, not a 500 with a line
  in the log: a case of `Failure` (`Refusal`), mapped in
  `Application.failureResponse` alone. `Follow.Loop.lasting` must list it.
