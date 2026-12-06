# The comparison with haskoin-store on regtest

What to know before work on `bench/check/store_compare.py`, on
`bench/check/hw_trial.py`, or before a run of either, on Bitcoin or on
Bitcoin Cash. The result and its known causes: decision 4 of
`architecture.md`. What `hw` itself does: `hw.md`.

## Running it

- `python3 -I bench/check/store_compare.py WORK --indexer BIN --bitcoind
  DIR --keep` keeps the chain and the servers (the indexer's log:
  `WORK/indexer.err`); `--reuse` asks again without making the chain,
  `--mempool-only` only the stages; `--stop` stops what `--keep` left.
- `hw_trial.py WORK --hw BIN` runs `hw` on what `--keep` left. It mines
  on the node: the miner of a run of Bitcoin Cash is then behind, and
  the WORK no longer takes `--reuse`.
- The default ports, 39201 on, lie in Linux's range of outgoing ports
  (32768 to 60999): a bind failed twice; `--ports 29201` avoids it. On
  the port of ZeroMQ, Bitcoin Core starts all the same and publishes
  nothing (`getzmqnotifications` is `[]`); Bitcoin Cash Node stops.
- A difference with a cause that `architecture.md` lists is counted by
  `known`, the others go to `WORK/differences.txt`.

## Bitcoin Core

- Bitcoin Core 32 wallets skip the blocks older than their birth: with
  mocked times, `setmocktime` before `createwallet`. Amounts go to the
  RPC as strings of 8 decimals: a float is refused.

## Bitcoin Cash Node

- `--chain bch` makes the chain of `test/data/bch-regtest/generate.py`,
  by import, with a second node as its miner. The keys are the same in
  every run, so the ids of a run are those of the last one.
- A full mempool raises the node's least fee, which decays only after a
  block that finds a transaction or a prioritisation in the mempool
  (`removeForBlock`): `lower_min_fee` prioritises an id of nothing.
- haskoin-store keeps a transaction that the node evicted or expired
  until its shared mempool starts again, though it reads the node's
  mempool every minute. Such a stage needs addresses and blocks of its
  own (`SILENT`): a coin of it in the best block made new differences.
- No `generateblock`: `prioritisetransaction ID 0 -100000000` keeps a
  transaction out of `generatetoaddress`.
