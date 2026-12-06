# The routes and the program

What to know before work on the modules of `Haskoin.Indexer.Web`, the
program in `app/`, `Haskoin.Indexer.Follow.Loop`, the scripts
`store_compare.py`, `store_timing.py` and `store_load.*` of `bench/check/`,
or `bench/http_load.py`. The design and the results are in
`architecture.md`: decisions 1, 4, 6 and 8, "Through HTTP" with "Against
haskoin-store", and "The calls of the program" in "Following the chain".
A trial of `hw` against the indexer: `hw.md`.

## haskoin-store as the reference

- The router to copy is `Haskoin.Store.Web.Router` and `handlePaths` of
  `../haskoin-store/src/Haskoin/Store/Web.hs`; the paths are the
  `resourcePath` of `Haskoin/Store/WebCommon.hs`. An unknown parameter
  names those of the first route passed over, in the order of `handlePaths`.
- haskoin-store cannot be built here without the network: the cache of
  Stack lacks several of its packages. A built haskoin-store 2.0.0 and
  Valkey are in the podman image `localhost/hw-regtest-services`. Run it
  with `--network=host` and `--entrypoint`; it ignores SIGTERM: `podman kill`.
- Its defaults, from `haskoin-store --help` in the image: 200,000 items,
  5,000 full items, an offset of 50,000, 100 items without a limit, a
  cache of 1 GB of RocksDB blocks; its runtime `-N -T -A64m` (`+RTS
  --info`). It gzips every answer when asked, at level 1, and `hw` asks.

## The comparison

- `python3 -I bench/check/store_compare.py WORK --indexer BIN --bitcoind
  DIR --keep` keeps the chain and the servers; `--reuse` then asks again
  without making the chain. After `--keep`, stop the node, the containers
  `compare-store-PORT` and `compare-valkey-PORT`, and the pid in
  `WORK/indexer.pid`. The indexer's log is `WORK/indexer.err`.
- The default ports, 39201 on, lie in Linux's range of outgoing ports
  (32768 to 60999): a bind failed once; `--ports 29201` avoids it.
- Bitcoin Core 32 wallets skip the blocks older than their birth: with
  mocked times, call `setmocktime` before `createwallet`.
- Amounts go to the RPC as strings of 8 decimals: a float is refused.
- A difference with a cause that `architecture.md` lists is counted by
  `known`; only the others go to `WORK/differences.txt`.
- `--reuse --mempool-only` asks the mempool stages again on a kept WORK.

## Measures

- `answers BLOCKS INDEX show-wallet 5000 500 22` prints the wallet of the
  measures of the library; `bench/http_load.py` asks its questions over
  HTTP. Its times are those that curl gives for each request: the 4 to 5
  ms of the start of curl are left out.
- An answer is encoded inside its turn (`ok` in `reply` of
  `Application`). A lazy body is encoded by Warp after the turn: 200
  answers of blocks at once took 7 GB, and an error in it had no log line.
- Many pages of 200,000 at once: flat memory, each takes 2 turns of 4.
- Memory that grows under small requests, in `[heap]`: the 16 KiB blocks
  of the recv of Hackage, not of `vendor/`, wait for a major collection:
  an `LD_PRELOAD` counter of `malloc(16384)` and `+RTS -S` show it.
- The program folds into its index once its tip layer holds 244 blocks:
  to time HTTP on a shared index, serve `application` with `fixedSource`
  of `layerAnswers (noNode ...)` over `settledLayers` of `withIndex`,
  under Warp, in a throwaway program: it writes nothing.

## Timing against haskoin-store

- `store_timing.py` (its head says how) times the servers (`--server NAME
  URL` adds one) on real data, or on a WORK of `store_compare.py --keep`:
  there give `--depth 0`, whose deeper blocks are empty. `--publish WALLET`
  spends 90 confirmed coins a run: mine a block between two runs.
- haskoin-store on testnet4 from a local node: one container with Valkey
  inside, `--peer 127.0.0.1:48333 --node-rpc http://COOKIE@127.0.0.1:48332
  --no-blockchain-info`. It synced in 15 minutes to 17 GB. Until it ends,
  it answers from block 0: `/health` `blocks.blocks` gives its height.
- Rootless podman has no cpuset controller: pin with `taskset -c CPUS
  podman run` (inherited), limit with `--memory M --memory-swap M`.
- `store_timing.py` gives a request no time limit and prints a case only
  when it ends: a request that never ends stops the run with no message.
  Watch that its output grows (a monitor on the line count).

## Load against haskoin-store

- `store_load.c`, `store_load.py` (series), `load_report.py`: heads say
  how. The bytes of each answer: `files/WORKLOAD-SERVER-once.csv`.
- Series before 2026-12-05 repeat one order a pass: their peaks of the p99
  every N / R s (pool of N, R a second) are the load's, not the server's.
- The indexer gzips nothing for a loopback client: measure its gzip from
  another address of this machine to 127.0.0.1 (`store_load.py --source`).
- A knee past as many clients as cores, even on `/health`: time-manager
  0.3 in the binary (`strings` shows it), or a `registerDelay` a request.
- haskoin-store answers 429 in 0.1 ms past about 112 long requests at
  once: such a point gives no capacity. It loads the node's mempool in
  its first minute: until then its balances differ from the indexer's.
- The runtime hands a waiting thread to an idle core, never a held one
  (`connectionsInTurn`, `apart` of `Web.Gate`; `-qm` stops all moves). Light
  requests beside pages wait for a slice (`+RTS -C`; `-V` alone does nothing).
  Waits: `+RTS -l`; reads: `syscr` of `/proc/PID/io`; `/proc/PID/task/*/sched`.
- `ptrace_scope` is 1 and `perf_event_paranoid` 4: no perf, and strace
  only of a child: start the indexer under `strace -f -c`.

## The gate

- The p99 of the sync is that of its heavy requests. When the light ones
  run at once, it rises, and the mean, clients / answers a second, stays.
- `killThread` returns before the stopped thread runs its handlers: a
  test that stops a question in the gate then waits for its counts
  (`waitAdmitted` of `GateSpec`).
- To measure bounds of the gate, read the bound from the environment in
  a throwaway tree (`unsafePerformIO (lookupEnv ...)` in `newGate`): one
  build for every bound.
- A bound of the gate is judged in the mix too (`store_load.py --mixed
  light 12666 2,8`, `heavytxs`): on 4 cores, 3 or 4 pages of 200,000 at
  once starved the light requests, where the closed loops liked 4. Pages
  of 5,000 (`limit=5000` in a copy of `heavytxs.tsv`) did not.

## The JSON of the answers

- A literal of a `Builder` (`OverloadedStrings`) writes one byte at a
  time: `lit` (`byteString` of a `ByteString`) in `Web.Json` wrote objects
  2.4 times as fast, and `char7` a list of hashes 3.7 times.
- Slower (2026-12-05): the fields of an object as one step of a builder
  (`ensureFree` and pokes), 10-20% for a transaction; `groupWith` over a
  page of unspent outputs, 11-17%. Find rows by comparing with the next.
- A property of `JsonSpec` whose values hold lists of lists made with
  `listOf` took 134 s: `fewOf` of `StoreValues` bounds each list to 6.
