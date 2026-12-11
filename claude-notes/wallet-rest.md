# Wallet mode: reading the chain through REST

What to know before work on `Haskoin.Indexer.Node.Rest`, its client
`Node.Rest.Client`, or `Haskoin.Indexer.Wallet.Rest`: the REST interface
of both nodes, the recorded answers, the test node and the measure. The
design and the measured numbers are in `architecture.md`, "Reading
through REST"; the answers and the words of the nodes are in
`test/data/rest/README.md`.

## The nodes

- REST off (`-rest=0`, the default) answers every path 404 with
  `Content-Length: 0`: `restIsOff` of `Node.Rest`. A node started for a
  measure needs `-rest=1` on its command line.
- `/rest/headers/1/HASH.bin` of a block out of the active chain is 200
  with an empty body, not 404. `/rest/tx` without `-txindex` finds the
  mempool only: 404 `TXID not found` for a transaction of the chain.
- A coin of `/rest/getutxos` is 4 bytes of 0, the height in 4 bytes, then
  the output: `unspentFrom` skips 8 bytes.
- Both nodes close a connection idle for 30 s, and Bitcoin Cash Node
  waits for an open one before it stops: `closeConnection` before a stop.

## Recording answers

- `python3 -B test/data/rest/record.py`: a scratch node on a copy of the
  fixture's block files with `-reindex` has the fixture's chain in less
  than a second. Bitcoin Core needs `-fastprune`; Bitcoin Cash Node
  `-upgrade9activationheight=115 -expire=0`.
- The spent outputs of a connected stale block: `invalidateblock` of the
  block of the main chain at its height, record, `reconsiderblock`. A
  stale block that was never connected has none (404 `undo not available`).

## Tests

- The node in the test process: `Haskoin.Indexer.RestNode` (Warp).
  `nodeAnswer` answers as the recorded node for a `View`; `withServer`
  takes any answer, `ClosingAfter`, `CutAfter`, `Silent`, `Stalled`.
  A raw answer of Warp (`responseRaw`) ends the connection after it.
- A change of view between two requests is deterministic with one
  connection only: with more, the readers fetch ahead.
- The whole index's facts of a block for a comparison: `scanSummary` with
  `firstTx = 0` (`RangeSpec.wholeFacts`). The record update of `spent` of
  `RestChain` is ambiguous in a spec: use `withoutSpent`.
- A `ByteString` literal keeps the low byte of each character: write the
  `…` of Bitcoin Core's words with `encodeUtf8`.
- The messages of cereal in a `Left` (`unspentFrom`): `Failed reading:
  MSG\nEmpty call stack\n` for `fail`, `too few bytes\nFrom:\tdemandInput\n\n`
  at the end.

## The code

- `checkBytes` and `checkSpent` give an `Either` whose `Right` is built
  lazily: `readBlock` evaluates each, or the giver of `readRange` would
  check every block in one thread (and `Map.Strict.insert` would run the
  checks inside `atomically`). The caller's function of `readRange` is
  `force`d in the reader the same way: its `NFData` must reach every byte
  (`Steps.BlockSorts`: `rwhnf` on strict fields of strict bytes).
- The work for each output and input (`walkBlock`, `spentOutputs`) must
  not allocate: with cereal and lists, testnet4 with 4 connections took
  66 s and 117 s of processor (46 s in the collector); loops into arrays,
  41 s and 53 s. `+RTS -s` on the measure shows it.

## The measure

- A throwaway against the release library (working notes, "For a
  timing"); the node's CPU is `utime + stime` of `/proc/PID/stat`.
- Mainnet ranges: `blocks.dat` of a whole index gives the size and the
  counts of each block (`Files.Blocks`), to pick the heaviest 500 blocks
  and to check the counts that a reading gives.
- On testnet4 most blocks are small: the large ones are near height
  100,000 (about 0.5 MB each).
