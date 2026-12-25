# Wallet mode: reading the chain through REST

What to know before work on `Haskoin.Indexer.Node.Rest`, its client
`Node.Rest.Client`, or `Haskoin.Indexer.Wallet.Rest`: the REST interface
of both nodes, the recorded answers, the test node and the measure. The
design and the measured numbers are in `docs/design/wallet/rest.md`, "Reading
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
- An answer that nobody reads is cut after 30 s only if it is larger than the
  buffers of the system (2.6 MB of it came from Bitcoin Core, 1.9 MB from
  Bitcoin Cash Node). To see a cut: testnet4 from height 100,000 on, or a
  regtest block of data outputs (`-acceptnonstdtxn=1 -datacarriersize=N`).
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
  A raw answer of Warp (`responseRaw`) ends the connection after it; for a
  reset, which Warp cannot give, `withResettingNode`.
- A change of view between two requests is deterministic with one
  connection only: it asks hash, block, spent outputs, one height after the
  other. While the action has block H, block H+2 is asked: the action can
  wait for that request (`RangeSpec.readingWith`).
- A node that ends in a spec: `cancel` the thread of `withServer` closes its
  port, but its open connections still answer: also answer `Silent`.
- The whole index's facts of a block for a comparison: `scanSummary` with
  `firstTx = 0` (`RangeSpec.wholeFacts`). The record update of `spent` of
  `RestChain` is ambiguous in a spec: use `withoutSpent`.
- A `ByteString` literal keeps the low byte of each character: write the
  `…` of Bitcoin Core's words with `encodeUtf8`.
- The messages of bytewise in a `Left` (`unspentFrom`): `Failed reading:
  MSG (at byte OFFSET)` for `fail`.

## The code

- The caller's function of `readRange` is `force`d in the reader, or the
  thread of the action would do that work: its `NFData` must reach every byte
  (`Steps.BlockSorts`: `rwhnf` on strict fields of strict bytes).
- The memory of a block of `readRange` is the one of a later block
  (`Rest.Room`): what the reader's function or `look` of `Rest.Lent` gives
  must hold no part of the block, lazily neither. A failure shows only when
  records are read after the action: `RangeSpec`'s `readKept`.
- The hand-over of `readRange` (`Rest.HandOver`) uses `MVar`s, not STM:
  with small blocks STM took half of the processor time
  (`remove_watch_queue_entries_for_trec` in a profile). A stretch of large
  blocks hides such a cost: time a change of the sync with `--area wallet` too.
- The work for each output and input must not allocate: with the old
  cereal and lists, testnet4 with 4 connections took 66 s and 117 s of processor (46 s
  in the collector); loops into arrays, 41 s and 53 s. Since then it is the
  walk in C, `cbits/haskoin_indexer_walk.c`, and `+RTS -s` shows the rest.
- The walk in C and `Wallet.Rest.Reference` (Haskell) must give the same
  records and refusals: `BlockSpec`'s `bothWalks` compares them, also on
  damaged bytes; a new refusal of bytes goes to both, the C enum and
  `refusalWords`; a defect of the caller (`STRIDE`) is an `error` instead.
- A `peek` of a `TxRecord` decodes its whole id (12 to 82 µs a block for
  the counts): read its words with `VS.unsafeCast` (`txCounts`).

## The measure

- A throwaway against the release library (working notes, "For a
  timing"); the node's CPU is `utime + stime` of `/proc/PID/stat`.
- The readers alone (is the reader or the action the limit of a sync?):
  `readRange` with `Follow.Steps.blockSorts` and an action that does nothing.
  First put the node's `blk` and `rev` files out of the page cache
  (`posix_fadvise`, DONTNEED), or a second reading is a third faster.
- Mainnet ranges: `blocks.dat` of a whole index gives the size and the
  counts of each block (`Files.Blocks`), to pick the heaviest 500 blocks
  and to check the counts that a reading gives.
- On testnet4 most blocks are small: the large ones are near height
  100,000 (about 0.5 MB each).
- The walk alone, no node: 16 mainnet blocks with their spent outputs in
  `~/.cache/haskoin-indexer-dev/wallet-mode/sample-blocks/` (`hashes.txt`),
  `checkBytes` then `checkSpent` in a loop; the address keys (one SHA-256
  of each script) take 36 of its 48 ns for each output or input.
