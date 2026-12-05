# Answers from the settled files

What to know before work on `Haskoin.Indexer.Answers`, the modules of
`Haskoin.Indexer.Settled`, or the benchmark `answers`. The design and the
measures are in `architecture.md`, "The cost of each question". The tip
layer joins the answers through `Settled.Confirmed`: `claude-notes/tip.md`.

## What haskoin-store answers

- A block answer carries the id of its coinbase (`pruneTx` keeps
  `take 1`): 2 reads for each block, `txs.dat` and the start of the block.
  `BlockData.outputs` leaves the coinbase out; the total of `blocks.dat`
  has it, and `settledBlockData` takes it away.
- `/block/latest` gives the 100 newest blocks, never height 0.
- A confirmed `TxData` has `rbf` and `deleted` false and the time of its
  block; `toTransactionWithId` builds the `Transaction`.
- Unspent outputs are ordered by `(block, Down (encode outpoint))`,
  newest first: in one transaction by the bytes of the index, 256 before
  1. `(height, position)` is the order of the transaction numbers, so an
  offset needs no fact of a transaction: `unspents` passes it by counts
  of whole transactions (`pageOutputs`), then `unspentOrder` sorts.
- What `hw` does with unspent outputs: it keeps those of its own
  addresses (`syncCoins` of `Wallet/Sync.hs`) and refuses the answer if a
  coin's script or value differs from its raw transaction
  (`checkListedCoins` of `Wallet/Database/Coin.hs`).
- `Limits`: limit 0 is all; `AtTx` starts at that transaction, and an
  unknown one gives nothing; `AtBlock h` starts at height h.
- An unspent output needs no read of the node's files (`unspentsOf`):
  its script is `addressToScriptBS` of the address asked, `.address` the
  `scriptToAddressBS` of it. In haskoin-core 3.0.0 a script with longer
  pushes has no address, so no key: the round trip is the same bytes.

## Traps that cost a measure

- A gate for all questions (`QSem`, or `TSem` of STM) made parallel reads
  10 to 100 times slower on 24 cores; a release of a `TSem` wakes every
  waiter. `inParallel` bounds the reads of a question, and `Web.Gate` the
  heavy and huge questions, each waiter on a value of its own.
- The runtime is slower with many cores on these questions: a block of
  5,000 transactions takes 30 to 50 ms with `+RTS -N4`, up to 180 ms with
  `-N24`, whatever the options of the collector. Compare at `-N4`.
- In a block, the spenders of each transaction come from an array:
  `drop` on the list for each transaction cost 40 ms for 12,000 outputs.
- `loadKeys` in `Files.Sorted` checked the table through lists that two
  checks shared: 0.5 GB held while the index opened. Walk numbers.
- A settled full transaction reads only its group of undo entries
  (`Settled.Txs.groupEntry`). The tip layer reads the whole record and
  decodes only its entry (`storedOutputsOf`); the transactions of a block
  decode it whole (`decodeStored`, 3 ms for a block).
- The median of the bench `answers` is printed to 10 µs, and its `gate`
  on mainnet gave 4,607 to 7,537 answers a second for one binary: a change
  of a few µs (the K of the groups, the lookup of an id) needs a throwaway
  timing of the part alone, on the fields of `Settled.Index.Index`.
- Time the walk to an entry on records seen once: on one record walked
  again and again, the processor learns its branches (23 µs, 105 µs on a
  first pass). Time `decodeStored` alone: after code that allocates, the
  collections fall in its time.
- `fromListWith (flip (<>))` puts each value at the end of its list:
  quadratic for one key of many values. A grouping of 200,000 unspent
  outputs of one address so ran for hours: prepend with `(<>)`, over the
  list reversed if the order counts. Regtest has 44 outputs per address.
- Versions of an answer: copy each `Answers.hs` under another module name,
  build them with a `Main` against the release library (working notes),
  time each call between two `performMajorGC` with `getRTSStats`. A page's
  wall time swung 30% with its reads; collector time and bytes did not.
- `spendersFrom` keeps only the id and the inputs asked of each spender:
  kept whole, the 2,500 spenders of a payout held 1 GB.
- An id by number comes from `Settled.Txs.idsOf` (the table of ids, one
  read for each run of `nearRuns`), never from a read and a hash. Give
  `Confirmed.ids` numbers near each other: one settled read spans the
  lowest to the highest.
- `inParallel` has a cost of its own: time it with items that do nothing.
  `pooled` with a list in an `IORef` and a `Map` cost 373 ms for 200,000
  items on 4 cores; a fetch-add counter and an array, 26 ms.
- A probe that times a pure computation in rounds: pass the round into
  it and compile with `-fno-full-laziness`, or GHC computes it once.
- A small `ByteString` kept from many reads, even a `BS.copy`, is pinned
  and keeps the block of memory it shares with the reads: 4 GB of live
  data for 1.5 million scripts. Keep a `ShortByteString` (`toShort`).
- Measure the memory with `+RTS -s` (most live data) and `-hT` (census by
  type); the census does not show the pinned blocks that are held.
- Facts of a page read for all its transactions first (ids, places,
  blocks) are all held at once. Run by run (`unspentsOf`): 1.5 million
  outputs 0.82 GB live, not 1.0, and 1.2 s, not 1.9; 10,000 outputs 15 to
  22 ms, not 13. A `together` inside each run made 10,000 take 39 ms.

## The benchmark and the mainnet check

- Never in the working tree: `rsync` the tree without `.stack-work` to
  the scratchpad, `stack build --bench --no-run-benchmarks` there; the
  binary is `$(stack path --dist-dir)/build/answers/answers`.
- `answers ... time ROUNDS QUESTION` asks one question alone (a page, a
  block with its ids, a transaction in full), for `+RTS -s` of it.
- Its KEY is the first 12 bytes of the SHA-256 of the output script, in
  hex. Busy keys: mainnet `a51e12c0be17fb8a659556b5` (the largest record,
  1.5 million unspent outputs), testnet4 `86be243a567dfeb71f040547`
  (`tb1p0nh8s5ap…`, 2.2 million).
- `answers ... --cold gate 64 RUNS 800 SEED tx100` asks through the gate
  of the server: the cost of a bound on a drive. Give each bound the same
  SEED, so that each cold run reads the same places.
- Cold runs raise the load to 8 to 10: the threads of the encrypted
  drive (`kcryptd`), not another program.
- `--cold` drops the pages of the index and of the node's files with
  `posix_fadvise`, which reads nothing and writes nothing. The smallest
  machine: `systemd-run --user --scope -q -p MemoryMax=8G -p
  MemorySwapMax=0 taskset -c 0-3 BINARY ... +RTS -N4`.
- `wallet` picks paid addresses with 20 transactions at most: an output
  picked at random pays a busy address more often than not.
  `--join` picks them again at each round, from 500 whole blocks, so a
  round is that load too: pick and questions allocate about 21 GB.
- `bench/check/answers_check.py` checks the JSON of the `show-*` modes
  against the bytes of the blocks, with a parser of its own. Run it with
  `python3 -I`; 23 blocks and 25 addresses took 13 minutes. Another
  network: `--network NAME` after INDEX, for it and for `answers`.

## Tests

- `test/Haskoin/Indexer/RegtestIndex.hs`: `withRegtestIndex` builds the
  regtest index once (`aroundAll`), `withChangedCopy` opens a damaged
  copy, `countedIndex` counts the reads of each file of a question.
