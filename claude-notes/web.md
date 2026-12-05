# The routes and the program

What to know before work on the modules of `Haskoin.Indexer.Web`, the
program in `app/`, `Haskoin.Indexer.Follow.Loop`, the scripts
`store_compare.py`, `store_timing.py` and `store_load.*` of `bench/check/`,
or `bench/http_load.py`. The design and the results are in
`architecture.md`: decisions 1, 4, 6 and 8, "Through HTTP" with "Against
haskoin-store", and "The calls of the program" in "Following the chain".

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
  --info`). It gzips an answer when asked, and `hw` asks (http-client).

## The comparison

- `python3 -I bench/check/store_compare.py WORK --indexer BIN --bitcoind
  DIR --keep` keeps the chain and the servers; `--reuse` then asks again
  without making the chain. After `--keep`, stop the node, the containers
  `compare-store-PORT` and `compare-valkey-PORT`, and the pid in
  `WORK/indexer.pid`. The indexer's log of blocks and folds is
  `WORK/indexer.err`.
- The default ports, 39201 on, lie in the range that Linux gives to
  outgoing connections (32768 to 60999): a bind failed once. `--ports
  29201` avoids it.
- Bitcoin Core 32 wallets skip the blocks older than their birth: with
  mocked times, call `setmocktime` before `createwallet`.
- Amounts go to the RPC as strings of 8 decimals: a float is refused.
- A difference with a cause that `architecture.md` lists is counted by
  `known`; only the others go to `WORK/differences.txt`.
- `--reuse --mempool-only` asks the stages of the mempool again on a kept
  WORK; a whole run took 13 minutes at a load of 1 to 3.

## Measures

- `answers BLOCKS INDEX show-wallet 5000 500 22` prints the wallet of the
  measures of the library; `bench/http_load.py` asks its questions over
  HTTP. Its times are those that curl gives for each request: the 4 to 5
  ms of the start of curl are left out.
- An answer is encoded inside its turn (`ok` in `reply` of
  `Application`). A lazy body is encoded by Warp after the turn: 200
  answers of blocks at once took 7 GB, and an error in it had no log line.
- Inside 4 cores and 8 GB, the server held 4.6 GB after 100 to 200 large
  answers at once, and gave it back only when the next questions came;
  64 pages of 200,000 unspent outputs at once killed it (haskoin-store: 16).
- The program folds into its index once its tip layer holds 244 blocks:
  to time HTTP on a shared index, serve `application` with `fixedSource`
  of `layerAnswers (noNode ...)` over `settledLayers` of `withIndex`,
  under Warp, in a throwaway program: it writes nothing.

## Timing against haskoin-store

- `store_timing.py` (its head says how) times both servers on a chain of
  real data, or on a WORK of `store_compare.py --keep`: there give
  `--depth 0`, whose deeper blocks are empty. `--publish WALLET` spends
  90 confirmed coins a run: mine a block between two runs.
- haskoin-store on testnet4 from a local node: one container with Valkey
  inside, `--peer 127.0.0.1:48333 --node-rpc http://COOKIE@127.0.0.1:48332
  --no-blockchain-info`. It synced in 15 minutes to 17 GB. Until it ends,
  it answers from block 0: `/health` `blocks.blocks` gives its height.
- Rootless podman has no cpuset controller: `--cpuset-cpus` fails. Pin
  with `taskset -c CPUS podman run`, and limit with `--memory M
  --memory-swap M`: the container inherits the affinity.
- `store_timing.py` gives a request no time limit and prints a case only
  when it ends: a request that never ends stops the run with no message.
  Watch that its output grows (a monitor on the line count).

## Load against haskoin-store

- `store_load.c`, `store_load.py` (series), `load_report.py`: heads say how.
- A knee past as many clients as cores, even on `/health`: time-manager
  0.3 in the binary (`strings` shows it), or a `registerDelay` a request.
- haskoin-store answers 429 in 0.1 ms past about 112 long requests at
  once: a point with refusals gives no capacity (128 clients: 96 %).
- haskoin-store loads the node's mempool in the first minute after a
  start: until then its balances differ from the indexer's.
- GHC's system threads come and go: count context switches over every
  thread ever seen in `/proc/PID/task`, keeping the counts of the ended.
- `ptrace_scope` is 1 and `perf_event_paranoid` 4: no perf, and strace
  only of a child: start the indexer under `strace -f -c`.
- Charts open in Chromium from `~/snap/chromium/common`, never in a series.
- `/health` at 250,000 a second grows the resident memory 20 MB/s, freed
  once idle: Warp's receive buffers are malloc'd, freed at major GCs only.

## The JSON of the answers

- A literal of a `Builder` (`OverloadedStrings`) goes through `cstring`
  of bytestring, one byte and one check at a time. `byteString` of a
  literal of a `ByteString` (`lit` in `Web.Json`) wrote objects 2.4
  times as fast; a list of hashes was 3.7 times as fast with `char7`.
- A property of `JsonSpec` whose values hold lists of lists made with
  `listOf` took 134 s: `fewOf` of `StoreValues` bounds each list to 6.

## haskoin-wallet against the indexer

- `hw` keeps everything in `~/.hw`, with no option for another folder,
  and a worktree refuses a command that sets `HOME`. Run it in the image,
  with a scratch folder as its home: `podman run --rm -i --network=host
  --entrypoint /usr/local/bin/hw -v ~/.local/bin/hw:/usr/local/bin/hw:ro
  -v SCRATCH:/root localhost/hw-regtest-services COMMAND`.
- Its setup reads 5 lines for one network: the networks, the default
  network, the type, the journal, the server.
- `hw sync` refuses a server whose `/health` fails: the indexer's fails
  while it does not hear the node or reads its whole mempool.
- A mnemonic goes on standard input (`podman run -i`): the 12 words,
  then an empty line for no passphrase. Write the output to a file, and
  show it only after a check that it holds none of the words.
- `hw` spends its own unconfirmed change, but never an unconfirmed
  payment from another wallet: wait for a block before you spend it.
- `hw preparesendall --coin` refuses `--leave-dust`.
