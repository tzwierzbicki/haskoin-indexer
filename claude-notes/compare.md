# The comparison with haskoin-store on regtest

What to know before work on the trial `store-compare` (`bench/trials`),
its stage of `hw` (`--hw`, `Trial.Hw`), or before a run, on Bitcoin or on
Bitcoin Cash. The result and its known causes: decision 4 of
`docs/design/decisions.md`. What `hw` itself does: `hw.md`.
It replaced `bench/check/store_compare.py` and `hw_trial.py`, deleted on
2026-12-14 (in git history).

## Building and running it

- A benchmark that `haskell-dev` neither builds nor runs. Build it with
  the flags of `haskell-dev build`, so the library's objects stay:
  `stack build --fast --ghc-options=-j8 --bench --no-run-benchmarks
  haskoin-indexer:bench:store-compare`. Each switch between it and
  `haskell-dev build` compiles the library again (190 modules), both
  ways: build the trial, copy it out, then go back.
- The program: `.stack-work/dist/x86_64-linux/ghc-9.12.5/build/store-compare/store-compare`.
  Copy it and the indexer out of `.stack-work` before a long run: a build
  replaces both under it.
- `store-compare WORK --indexer BIN [--chain bch] --store-image IMAGE`,
  in the scope of 40 GB. `--help` lists the options. With no
  `--bitcoind DIR`, the node is that of the PATH, else one downloaded
  (`TestBitcoind.testNode`, for each chain).
- The store: by default `/bin/haskoin-store` of the flake of haskoin-store
  at `Trial.Servers.storeFlake`, which Nix builds on a first run;
  `--store-image` takes an image instead. Develop with the images, by
  digest: `ghcr.io/jprupp/haskoin-pod-btcreg@sha256:0de23ceb…` and
  `-bchreg@sha256:b2c8b827…` (the full digests: haskoin-wallet's
  `regtest/images`). Valkey always comes from the flake, from its cache.
  The images are another build than the flake's 3.0.0: on 2026-12-20
  they gave 40 new differences on each chain (`OPTIONS` in `Allow`, a
  height of 2^32 read as 0), and `hw` 0.10.0 refused them. A check
  before a release uses the flake.
- A new pin of `storeFlake`: check its 40 digits against
  `git -C ../haskoin-store rev-parse`; no build or spec reads it, and a
  wrong one stops the run at once (Nix: HTTP 422, "No commit found").
- `--keep`: the trial stays alive and holds the nodes, Valkey, the store
  and the indexer (testbed ends them with it); `--stop` sends SIGTERM to
  the pid in `WORK/trial.pid`. `--reuse` asks what still answers, and
  starts the others: the node's and the store's data are in WORK.
- Ports from FIRST (default 29201, below Linux's outgoing range 32768 to
  60999): RPC, P2P, unused (Valkey is on a socket), store, indexer,
  ZeroMQ, miner, then for `--hw` wallet mode, the pruned node's RPC and
  its ZeroMQ (+7 to +9, as `hw_trial.py` had them).
- A difference with a cause that `docs/design/decisions.md` lists is counted by
  `Trial.Known`, the others go to `WORK/differences.txt`
  (`Trial.Compare`), in the format of the Python.

## The stage of `hw` (`--hw BIN`)

- After the comparison, in the same run: against the whole index, wallet
  mode, and on Bitcoin wallet mode on a pruned node, one run each, all
  of `hw_trial.py`'s checks. A failed run prints `failed: STEP: WHY`, the
  next goes on, and the trial ends with 1. `hw.md`: the image of `hw`.
- A run of the stage needs the whole comparison before it (about 10
  minutes): there is no stage alone, as `hw_trial.py` on a kept WORK was.
- Each read of `WORK/wallet-index.err` starts at the length before the
  start it checks: `hw_trial.py` read the whole file, so a second run on
  one WORK found the new first sync of the first at once.

## What differs from the Python

- `--image` (the store's image) is gone: `--store-image`, and the flake
  by default. The default ports are 29201, not 39201.
- The four addresses spread over the grid were `random.sample(names, 4)`
  with seed 7: now four spread evenly over the sorted names
  (`Trial.Requests.spread`).
- The chain of Bitcoin Cash (`Trial.Cash.Kit`, `Chain`, `Scenario`) is
  also the chain of `test/data/bch-regtest`, which the benchmark
  `cash-test-data` makes with it (`Trial.Cash.TestData`; its README says
  how). A change that moves one hash changes the test data: run
  `cash-test-data --out SCRATCH` and `cmp` its five files with the
  committed ones. `generate.py`, the Python it was ported from, is gone.

## Haskoin Store 3

- It needs `--user 0:0` (the node's files are mode 600), the blocks folder
  mounted at the same path, `hashblock` (and `sequence` or `hashtx`)
  published, and `-maxtipage` on the node, or it waits out a first download.
- Since 3.0.0 it ends at its start ("stopped before its group was ready")
  unless Valkey has `--maxmemory` above 0 and a `volatile-` policy
  (`evictionProblem` of its `Startup.hs`): `eviction` of `Trial.Servers`.
- It compresses for the loopback, the indexer does not: a client from
  another address (`Trial.Ask.otherSource`) compares the codings.
- Some differences come and go with the order in which the store hears
  the node: the second of a transaction given back on Bitcoin Cash
  (`returnedLate`). A cause seen once is not gone because the next run
  lacks it: drop a cause of `Trial.Known` only when the store's code
  proves it gone (as `held` > `known`, OPTIONS and 2^32 at cc09fef).
- Bitcoin Cash Node takes back 10 blocks at most from a peer
  (`bad-header-finalization` past that), any depth by `invalidateblock`.

## Bitcoin Core

- Bitcoin Core 32 wallets skip the blocks older than their birth: with
  mocked times, `setmocktime` before `createwallet`. Amounts go to the
  RPC as strings of 8 decimals: a float is refused (`Trial.Rpc.coins`).
- A wallet call goes to `/wallet/NAME`: `Node.Rpc.walletRpc`.
- A node started again on a WORK has no wallet loaded: `createwallet`
  does not mark one for the start (the Python failed so on `--reuse`
  after a run that stopped). `Trial.Nodes.loadWallets` loads them.

## Bitcoin Cash Node

- `--chain bch` makes the chain of the test data with a second node as
  its miner, which derives the keys and signs (`importprivkey`,
  `signrawtransactionwithkey`). The keys are the same in every run.
- A full mempool raises the node's least fee, which decays only after a
  block that finds a transaction or a prioritisation in the mempool
  (`removeForBlock`): `lowerMinFee` prioritises an id of nothing.
- haskoin-store 3 keeps a transaction that the node evicted or expired
  until its next block. Such a stage needs addresses and blocks of its
  own (`silentKind`): a coin of it in the best block made new differences.
- The stage of one-minute blocks dates blocks in 2027, and takes them out
  at its end: a mocked clock makes wallet mode take the node for
  restarted at each look, and the node refuses its own blocks below a
  median time ahead of the clock.
- testbed runs each node in a private folder as its working folder: a
  relative `-datadir` fails there ("does not exist"), so pass absolute paths.
- The coinbases of the chain of the test data claim the whole subsidy,
  which the node takes: `answers_check.py` and `totals_check.c --cash` name each block
  after the switch as a failure.
