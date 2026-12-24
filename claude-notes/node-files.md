# The node's files

What to know before code reads the block files, the undo files or `xor.dat`
of a Bitcoin Core node, or uses the modules of `Haskoin.Indexer.Node`. The
formats themselves are in the module headers and in
`test/data/regtest/README.md`; those of a Bitcoin Cash Node, and how they
differ, in `test/data/bch-regtest/README.md`.

## Using the readers

- The map of a folder: `openBlocksFolder net path`, `surveyFolder
  walksAtOnce folder` (fewer files at once make a cold map up to 7 times
  slower), then `chainTo tip tree pairing` with the node's best block, or `bestChain
  tree pairing` without it. Read the `ChainMap` with `chainBlock`,
  `chainBlocks`, `chainTip`, `chainByFile`: `b.block.*`, and `b.undo` is the
  place of the undo record.
- A change to `surveyFolder`: nothing may use the walks of the block
  files after their tables are joined, or they stay live while the blocks
  are linked. Check `maximum residency` of `scan-chain BLOCKS --records
  --files 5798-5897 +RTS -s` on mainnet: 261.5 MB; 335 MB with the walks.
- A block is a row of arrays (`BlockTable`, `HashIndex`). `chainBlocks`,
  `linkedBlocks` and `fileBlocks` build lazy lists of a million values: read
  one once and do not keep it, keep the `ChainMap` and ask again.
- A walk takes how to pack its records first: `blockRecords id` and
  `undoRecords id` give lists, `blockTable` and `VU.fromList` give arrays.
- One block: `readBlock`, then check that its first 80 bytes hash to
  `b.block.hash`. Nothing else guards a block that the node is still
  writing. Its undo data: `readUndo`, `checkUndo b.block.header.prev`, then
  `decodeUndo`.
- A whole file in memory: `Kernel.Scan.unmask key 0` on its bytes, or
  `unmaskInPlace` on a buffer, then `bytesFile` for the walks.
  `BlockFiles.unmask` is the slow reference that the tests compare with.
- `decodeUndo` checks nothing against the block. The caller checks that the
  undo data has one output for each input. On a failed checksum in a file
  paired by order, `pairAgain`. On a `Doubt`, try its other records.

## Traps

- A record starts with `(factsOf net).fileMagic` (`Haskoin.Indexer.Networks`),
  not haskoin-core's `net.magic`, the magic of messages: `e3e1f3e8` for
  `bch`, whose files start with `f9beb4d9`. Regtest shares `fabfb5da` and
  its first block with Bitcoin: only the node's name tells them apart.
- "Has an undo record" is not "was connected": a block never connected gets
  the record of a rival with the same parent when both have a coinbase
  only, because the undo data is the same byte `00`. Stale block 50 of the
  regtest data is one.
- An undo record that the node is writing ends inside the reserved room:
  a walk takes it, and `checkUndo` fails. Whoever pairs by checksum tries
  again later (`addRecords` of `Follow.Watch`). In a spec: `grownTo`, then
  `zeroBytes` on the 32 bytes after the undo data (`files.json`).
- A walk is evaluated when it returns, but a `Pairing` of `pairByChecksum`
  is lazy: force it (`deepseq`) before it is kept, or it keeps the blocks
  of its file as values and the bytes of the undo file.
- bytewise: `getByteString` copies and `getBytes` gives a slice of its input.
  A header of a record and a script of `decodeUndo` are copies. A small
  `ByteString` is pinned: a million of them kept alive hold 4 kB each.
- To see whether a value keeps bytes alive in a throwaway program, do not
  name those bytes after the collection: the check then shows them live.
- `foldMap` over `BlockTable` copies at each step: join with `mconcat`.
- Read a node's file through `withNodeFile` (a descriptor): a `Handle`
  allocates 2 kB at each `hSeek` and `hGet`.
- A read at a place goes through `Node.OpenFiles`: never close a
  descriptor that another thread may hold, take no lock on a hit (the sync
  lost 4 to 13 % with a map changed at each read: its module head), and
  change a word of users only by `changeWord`, whose property checks one close.
- The readers in Haskell ask the state of an open file at each read on
  purpose: a size kept for a second failed `BlocksFolderSpec` (a file deleted
  or replaced) and `AnswerRulesSpec`. Only a kernel that proves its bytes may
  skip it, by `withKeptFileUnasked` (the head of `Node.OpenFiles`).
- The calls of the system of one question: `strace -f -c` on the bench
  `answers ... gate 1 1 N SEED tx`, for N and 2N, and the difference.
  Since `OpenFiles`, `openat` counts its misses, not the node's reads.
- Only the first question of a process slow, by milliseconds: `strace -f
  -T -e trace=openat` shows whether the openings that pass 64, 128, 256
  descriptors wait 5 to 7 ms, while the kernel grows its table
  (`makeRoomFor` of `OpenFiles`). A bench run is a new process each time.
- A 99th centile of ms where the median is µs, in the mode gate of the
  bench `answers` (threads that never block): a wait on an `MVar`, or the
  return of a `safe` call, lasts until the thread that runs on the core
  stops. `+RTS -l`: time from each stop of a thread to its next run.
- A test that writes bytes as a Haskell string: `"\x00f"` is one
  character, not two. Write hex and decode it.
- A throwaway that reads every record with `pooled` and keeps a lazy result
  for each keeps every record: `evaluate` each result. Lazy results on the
  30 GB of undo files of Bitcoin Cash filled 40 GB in 37 s.
- A `-reindex` of a node that is not pruned writes each undo file again
  from offset 0, in place (`FindUndoPos` starts at the wiped undo size):
  the size may stay, only the times change. `CleanupBlockRevFiles`
  deletes them only with `-prune` (Bitcoin Core 32.1, `blockstorage.cpp`).

## Not checked

- The map was run on a mainnet node during and after its first sync
  (height 978,160), and on a mainnet node of Bitcoin Cash Node (980,542,
  no `xor.dat`): no stale block, no file paired by checksum, no undo data
  of before version 0.15. These are tested on regtest or made-up bytes only.
- A node with a snapshot of the unspent outputs (assumeutxo), a node
  during a `-reindex`, and the files left by a crash were never read.
