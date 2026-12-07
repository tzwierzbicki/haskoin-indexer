# The node that the indexer runs

What to know before work on the modules of `Haskoin.Indexer.Managed`, on
`ownNode` of `app/Main.hs`, on the download of Bitcoin Core or of Bitcoin
Cash Node, or on a trial of a start with no `--node`. The design, what was rejected and what was
tried are in `architecture.md`, "The node that the indexer runs".

## Tests

- The start, the watch and the stop run with `test/data/managed/
  fake-node.sh` in the place of `bitcoind`: `withNode` of
  `Managed/NodeSpec`. One case needs a `bitcoind` on the `PATH`, and is
  pending without one.
- A spec that runs the program itself: `builtIndexer` and `startIndexer`
  of `test/Haskoin/Indexer/Programs.hs`. With `--bitcoind` of
  `fake-node.sh` it waits for an RPC that never answers, its locks held,
  until SIGTERM: `withRunning` of `FolderLockSpec`.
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
- The pid of a program started with `setsid`: `pgrep -x haskoin-indexer
  -a | grep DIR`.
- A regtest node killed with SIGKILL loses the blocks that it had not
  written: `Blocks 1 to 120 left the chain.` after its restart is right.

## Traps

- A port that a node left a moment ago refuses a plain `bind` for some
  seconds. `listenOn` of `Managed.Node` sets `ReuseAddr`, as Bitcoin Core
  does: without it the node got new ports at each quick restart.
- A wait in the release of a `bracket` can be interrupted: a second
  signal ended the wait for the node, and a later one killed the program
  after its `try`. Hence `uninterruptibleMask_` in `stop`, and the
  handler of `main` that counts the first signal only.
- A race of the start, the watch or the stop: delay the thread that waits
  for the process (`spawn`) by 1 s in a throwaway edit, and the case fails
  every time. Under load, the spec binary in a loop beside 48 busy loops
  failed "is not started twice" 8 times in 150 before `hasEnded`.
- `bitcoind --version` of Bitcoin Core 32.1 makes `~/.bitcoin`, or
  rewrites its `settings.json`: run either program only with `-datadir` of
  a scratch folder or a scratch `HOME`. `askIdentity` gives a temporary one.
- A `bitcoin.conf` with `rpcpassword` makes the node write no cookie:
  `nodeArguments` gives `-rpcpassword=`, which Bitcoin Core 32.1 takes
  for none (`InitRPCAuthentication`).
