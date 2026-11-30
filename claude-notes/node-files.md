# The node's files

What to know before code reads the block files, the undo files or `xor.dat`
of a Bitcoin Core node, or uses the modules of `Haskoin.Indexer.Node`. The
formats themselves are in the module headers and in
`test/data/regtest/README.md`.

## Using the readers

- The map of a folder: `openBlocksFolder net path`, `surveyFolder n folder`,
  then `chainTo tip tree pairing` with the node's best block, or `bestChain
  tree pairing` without it. A block of the chain is `b.block.*`, and
  `b.undo` is the place of its undo record.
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

- "Has an undo record" is not "was connected": a block never connected gets
  the record of a rival with the same parent when both have a coinbase
  only, because the undo data is the same byte `00`. Stale block 50 of the
  regtest data is one.
- `SpentOutput.script` of a script that is stored as it is shares the
  memory of the undo record, and keeps the whole record alive. Copy it
  before it is kept for long.
- The walks are lazy where they can be: a result that is kept must be
  forced (`deepseq`), or it keeps every range read from the file alive.
- A test that writes bytes as a Haskell string: `"\x00f"` is one
  character, not two. Write hex and decode it.

## Not checked

- The map was run on a mainnet node during its first sync: no stale block,
  no file paired by checksum, no key of zeros, no undo data of before
  version 0.15. These paths are tested on the regtest data or on made-up
  bytes only.
- A node with a snapshot of the unspent outputs (assumeutxo), a node
  during a `-reindex`, and the files left by a crash were never read.
