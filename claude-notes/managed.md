# The node that the indexer runs

What to know before work on the modules of `Haskoin.Indexer.Managed`, on
`prepareNode` of `app/NodeStart.hs`, on the download of Bitcoin Core or of Bitcoin
Cash Node, or on a trial of a start with no `--node`. The design, what was rejected and what was
tried are in `architecture.md`, "The node that the indexer runs".

## Tests

- The start, the watch and the stop run with `test/data/managed/
  fake-node.sh` in the place of `bitcoind`: `withNode` of
  `Managed/NodeSpec`. One case needs a `bitcoind` on the `PATH`, and is
  pending without one. Two nodes at once: `withTwo` of `Managed/NodesSpec`.
- A spec that runs the program itself: `withProgram`, `startIndexer`,
  `stopNodeIn` and `terminate` of `Programs` (a dead child may be reaped
  already, and `signalProcess` then throws). With `fake-node.sh` as
  `--bitcoind`, locks held until SIGTERM: `withRunning` of `FolderLockSpec`.
- Its outputs in pipes, the standard error broken or full: `withPiped`
  and `Errors`, whose read ends are close-on-exec. With `createPipe` of
  `System.Process` the program holds a copy of the read end, and the pipe
  never breaks: the spec passed on the code it was to catch.
- The program beside a node of the user's: `withUserNode`, `mine`,
  `bestServed`. A failure of its follower: 102 blocks before the start,
  then `invalidateblock` of block 1, under the settled blocks (`LogSpec`).
- A program that ends at once still runs at the first look of
  `withManagedNode`: a case on such a program gives the readiness
  `Silent`, as a dead RPC does, never `Ready`.
- The archives of `test/data/managed` come from `make.sh` there, with the
  same bytes at each run. A test names their SHA-256 as `sha256sum` gives
  it: run `make.sh` and update the literals together.
- `fake-node.sh` answers `--version` with a program that the indexer
  does not know. A test of a known program copies `fake-version.sh` into
  a new folder with its line (`askedVersion` of `Managed/FetchSpec`); it
  writes its data folder as Bitcoin Core does, to catch a write in home.
- The start in C: `cbits/check/spawn_check.c` and `Managed/SpawnSpec` run
  real children; each check failed with its step taken out of the C: prove
  a new one so. `haskoin_indexer_spawn_paused` pauses before step 6, 11, 14.
- The line `Confining` depends on the kernel: a case that compares the
  events of a node tells them through `lifeOnly` of `Programs`.
- A confined child of `spawn_check` needs `/proc` in its rule: LeakSanitizer
  reads `/proc/PID/task` at its end. A system that refuses Landlock:
  `probe_under` there, a helper under a filter of its own.
- A case that needs a parent that SIGKILL ends: the spec program runs
  itself again (`getExecutablePath`) with `--match` of one case, which
  exists only when `HASKOIN_INDEXER_TEST_KILLED_PARENT` is set
  (`Managed/WalletNodeSpec`).
- A new release of either program: the table of `Managed.Release`, with
  the size of each archive, the literals of `Managed/ReleaseSpec` and
  `Managed/FetchSpec`, and the hashes of its README section, of the
  archives and of the programs (`tar -xzOf ARCHIVE DIR/bin/bitcoind |
  sha256sum`). The release of Bitcoin Cash Node is `checked` plus `.0`.

## Trials

- The program asks before a first start when `~/.bitcoin` has block
  files of the network or the `PATH` has a `bitcoind`, as on this
  machine, and stops without a terminal: give `--node-data` in a script. To answer the question: `printf 'y\n' | script -qec
  "BIN ..." /dev/null`.
- The download for real: `env HOME=SCRATCH PATH=/usr/bin:/bin BIN --net
  btcreg --dir DIR`, under `script` with `printf '\n'` for the question
  `[Y/n]`. It keeps `SCRATCH/.haskoin-indexer/bitcoin-core-32.1/bitcoind`.
- A first download in minutes: a `bitcoin.conf` in the folder of the
  node with `[testnet4]` and `connect=127.0.0.1:48333`, beside the
  testnet4 node of the machine. 15 GB, 2.5 minutes, then the build.
  `--net bchtest4` needs nothing: 0.4 GB from the network in 5 minutes.
- `bitcoin-cli` on the node of the program: `-regtest -datadir=NODE
  -rpcport=$(awk '/^rpc/{print $2}' NODE/indexer-node)`, with the
  `bitcoin-cli` of the same program. Bitcoin Cash Node's has no
  `-generate`: `generatetoaddress N ADDRESS` after `createwallet`.
- The expiry of Bitcoin Cash Node: `upgrade2027activationtime=1700000000`
  under `[regtest]` or `[test4]` in `NODE/bitcoin.conf`. Its RPC refuses
  1 s after its start; a date 10 days ahead gives the warning at once.
- A program's pid after `setsid`: `pgrep -ax haskoin-indexer | grep DIR`.
- A trial of `proxy=unix:PATH`: Bitcoin Core connects to a private address
  without the proxy; `connect=peer.invalid:18444` goes through it, offline.
- A full pipe whose reader sleeps, in Python: `fcntl(write_end, 1031,
  4096)` (F_SETPIPE_SZ), then write to it non-blocking until it refuses
  (`fill` of `Programs` in a spec).
- A regtest node killed with SIGKILL loses the blocks that it had not
  written: `Blocks 1 to 120 left the chain.` after its restart is right.
- The node of the whole index before and after a change of the start:
  `/proc/PID/cmdline`, `status` and `fd` of the node, the descriptors as
  a set of targets. `SigQ` counts the signals of the whole user: it
  differs at every run.

## Traps

- A port that a node left a moment ago refuses a plain `bind` for some
  seconds. `listenOn` of `Managed.Node` sets `ReuseAddr`, as Bitcoin Core
  does: without it the node got new ports at each quick restart.
- A fixed port of 32768 to 60999 (`ip_local_port_range`) may be held by
  a connection: 44212 was, with no listener. On Linux 7.0, `connect` takes
  even ports and `bind` to port 0 odd ones. A spec asks `freePort` of
  `Programs`; a scratch node that fails to bind its RPC: start it again.
- The death signal comes when the thread that forked ends, not the
  process: `startChild` of `Managed.Spawn` forks in a `forkOS` thread
  that then waits for the child. Only the kill case of `WalletNodeSpec`
  sees a fork or a wait moved to another thread.
- A write to a standard output whose reader has ended throws: GHC
  ignores SIGPIPE. Its top handler then ends the program with the code 0
  and no message (GHC issue 2699); the thread of a signal writes the error.
  So every line of `Main` goes through `say`, `warn` or `logLine`, never
  `putStrLn`, and a callback given to the library writes through them.
- A line that `timeout` gives up on a full pipe: on regtest, a line of the
  log was lost, lines of a stop came out later; the exit waited for the reader.
- A node's `SigIgn` of 0x1000 is SIGPIPE, which `bitcoind` ignores
  itself: the start resets every signal (`cat /proc/self/status` shows 0).
- A wait in the release of a `bracket` can be interrupted: a second
  signal ended the wait for the node, and a later one killed the program
  after its `try`. Hence `uninterruptibleMask_` in `stop`, and `Signals`
  of `Managed.Nodes`, which runs the action of the first signal only.
- A race of the start, the watch or the stop: delay the thread that waits
  for the process (`startChild` of `Managed.Spawn`) by 1 s in a throwaway
  edit: the case fails every time. Under load, beside 48 busy loops, "is
  not started twice" failed 8 times in 150 before `hasEnded`.
- A node just started looked ended under load ("is not started twice"):
  its `/proc/PID/cmdline` is empty a moment after exec. Step 14 of the C start.
- `bitcoind --version` of Bitcoin Core 32.1 makes `~/.bitcoin`, or
  rewrites its `settings.json`: run either program only with `-datadir` of
  a scratch folder or a scratch `HOME`. `askIdentity` gives a temporary one.
