# Answers from the settled files

What to know before work on `Haskoin.Indexer.Answers`, the modules of
`Haskoin.Indexer.Settled`, or the benchmark `answers`. The design and the
measures are in `docs/design/cost-of-questions.md`, "The cost of each question". The tip
layer joins the answers through `Settled.Confirmed`: `claude-notes/tip.md`.

## What haskoin-store answers

- A block answer carries the id of its coinbase (`pruneTx` keeps
  `take 1`): one read of `ids.dat`, no read of the node's files.
  `BlockData.outputs` leaves the coinbase out: `settledBlock` takes
  `minted` of the block's record away from its `outputValue`.
- `/block/latest` gives the 100 newest blocks, never height 0.
- A confirmed `TxData` has `rbf` and `deleted` false and the time of its
  block; `toTransactionWithId` builds the `Transaction`.
- Unspent outputs are ordered by `(block, Down (encode outpoint))`,
  newest first: in one transaction by the bytes of the index, 256 before
  1. `(height, position)` is the order of the transaction numbers, so an
  offset needs no fact of a transaction: `unspentParts` cuts the merged
  outputs by rank to whole transactions, and `orderRows` orders each.
- `hw` refuses unspent outputs if a coin's script or value differs from its
  raw transaction (`checkListedCoins` of `Wallet/Database/Coin.hs`).
- `Limits`: limit 0 is all; `AtTx` starts at that transaction, and an
  unknown one gives nothing; `AtBlock h` starts at height h.
- An unspent output needs no read of the node's files (`unspentParts`): its
  script is the script of the address asked. Only one with the token
  mark (bit 62 of its amount, `Scan.Tokens`) reads its transaction.

## Traps that cost a measure

- A gate for all questions (`QSem`, or `TSem` of STM) made parallel reads
  10 to 100 times slower on 24 cores; a release of a `TSem` wakes every
  waiter. `inParallel` bounds the reads of a question, and `Web.Gate` the
  heavy and huge questions, each waiter on a value of its own.
- The runtime is slower with many cores on these questions: a block of
  5,000 transactions takes 30 to 50 ms with `+RTS -N4`, up to 180 ms with
  `-N24`, whatever the options of the collector. Compare at `-N4`.
- Whole transactions (`Settled.FullTxs`) are bytes, `TxRun`, until the
  answer is written. The server asks `answerByIds` (`Settled.CachedTxs`, JSON
  from `Kernel.Fetch`, cold bytes too), and `foundByIds` is the path in Haskell for what it
  leaves: a spec reads them with `transactionsFrom`, `foundTransactions`.
- Compare what two builds allocate for a page at `+RTS -N1`, A B B A: at
  `-N4` one binary swung by 11 MB of 8.3 GB, at `-N1` by 1 kB (once 15 MB).
- Time the walk to an entry on records seen once: on one record walked
  again and again, the processor learns its branches (23 µs, 105 µs on a
  first pass). Time `decodeStored` alone: after code that allocates, the
  collections fall in its time.
- `fromListWith (flip (<>))` puts each value at the end of its list:
  quadratic for one key of many values. A grouping of 200,000 unspent
  outputs of one address so ran for hours: prepend with `(<>)`, over the
  list reversed if the order counts. Regtest has 44 outputs per address.
- Versions (copies of `Answers.hs`) or steps of an answer: a `Main` on
  the release library (working notes), each between two `performMajorGC`,
  `getRTSStats` under `+RTS -T` (or "GC stats not enabled"). A page's
  wall time swung 30% with its reads; collector time and bytes did not.
- A spender and its input come from `spenders.dat` alone, its id from
  `idsOf`: nothing of the spender is read. A test that it is the right
  input is a test of the build (`Build/SpendersSpec` against chain.json),
  not of an answer. No `encode` in a loop: 4.7 kB for one `OutPoint`.
- An id by number comes from `Settled.Txs.idsOf` (the table of ids, one
  read for each run of `nearRuns`), never from a read and a hash. Give
  `Confirmed.ids` numbers near each other: one settled read spans the
  lowest to the highest.
- `inParallel` (`FanOut`) costs on its own: time it alone, on items that do
  nothing (200,000 on 4 cores: 29 ms). Its header has the ways that lost.
- A read that misses its bytes ends its item with `ColdReads` (`Cold`), and
  `FanOut` runs it again: an item must do no harm when run twice. A new read
  goes through `Cold.positionedFile`, or `untilRead` for a kernel. Note
  independent reads together: each round costs all the reads before it.
- A spec with cold files: `withColdCopy` (`RegtestIndex`), on `/var/tmp`, as
  tmpfs counts as memory. `fromDrive` ends an attempt with no named read, as a
  system that cannot say what is in memory: the threads that wait.
- A page's long parts at once (`togetherFor`) tripled light waits in a mix,
  fewer threads did not help; one item of `inParallel` a part (`txParts`) did.
- A probe that times a pure computation in rounds: pass the round in and
  build with `-fno-full-laziness`, or GHC computes it once. A copy in a
  probe builds at `-O2`, the library at `-O1`: a `foldr` over `[0 .. 3]`
  allocated a list a call, a read of ids 479 B an id, not 700. Time the library.
- A small `ByteString` kept from many reads, even a `BS.copy`, is pinned
  and keeps the block of memory it shares with the reads: 4 GB of live
  data for 1.5 million scripts. Keep a `ShortByteString` (`toShort`).
  The census of `-hT` misses pins.
- The rows of a page of an address never become values: `addressTxsBy` and
  `unspentsBy` of `Answers` give each part to a writer. `txRows` and `outputRows`
  of `Kernel.Rows` read a part; what they leave (tip layer, a defect), and
  a counted index, takes `txRowsWaiting`, `outputRowsWaiting` of `Settled.Rows`.

## The benchmark and the mainnet check

- Never in the working tree: `rsync` the tree without `.stack-work` to
  the scratchpad, `stack build --bench --no-run-benchmarks` there; the
  binary is `$(stack path --dist-dir)/build/answers/answers`.
- `answers ... time ROUNDS QUESTION` asks one question alone (a page, a
  block with its ids, a transaction in full), for `+RTS -s` of it.
- Its KEY: the first 12 bytes of the SHA-256 of the output script, in
  hex. Busy keys: mainnet `a51e12c0be17fb8a659556b5` (1.5 million unspent
  outputs), testnet4 `86be243a567dfeb71f040547` (2.2 million).
- `answers ... --cold gate 64 RUNS 800 SEED tx100` asks through the server's
  gate; one SEED for all bounds reads the same places. Warm, 64 clients: its
  client threads never stop, and hold their core a whole slice: a p99 of 15
  to 18 ms, once 48; 48 to 77, and 14 % more answers, with `+RTS -C0.02`.
- `--cold` drops the pages of the index and of the node's files with
  `posix_fadvise`, which reads nothing and writes nothing; its load of 8 to
  10 is the threads of the encrypted drive (`kcryptd`). A place read again
  after the drop comes faster, from the drive: one variant a place.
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
