# The scanner of blocks

What to know before code scans blocks, or changes the scanner kernel
(`cbits/haskoin_indexer_scan.*`), its records (`Haskoin.Indexer.Scan.Record`)
or its binding (`Haskoin.Indexer.Kernel.Scan`). The C header says what the
kernel does and what it refuses.

## Using the scanner

- A whole file: read it into pinned memory, `unmaskInPlace`, then one call
  of `scanBlocks` with the places of the chain map. Compare each
  `merkleRoot` with `b.block.header.merkle` of the map: the kernel returns
  the root and does not compare, because only the header of the map was
  proven by its hash.
- The root proves the ids, not the witnesses: a changed witness byte gives
  the same ids and the same root.
- `BlockScan.txs` of every block of one call shares one array: a scan that
  is kept keeps the records of the whole file alive. Copy what is kept.
- The binding refuses, before any read, a count of transactions above the
  size of the block divided by 60, as `WrongTxCount` at offset 0. The C
  kernel alone gives `TRUNCATED` for the same bytes.

## Changing the kernel

- A field added to a record changes three places together: the struct, its
  `_Static_assert` in the C file and the `Storable` instance.
- `Refusal` is in the order of the C enum, from 1. Add to both at the end.
- Inputs and outputs are stepped over in `skip_inputs` and `skip_outputs`
  only: the records of the next step are emitted there, into further arrays
  with a capacity each. The totals of a first scan give their exact sizes.
- Bitcoin Core is the authority on the format, and a regtest node of one's
  own says whether it decodes a block: `submitblock` answers "Block decode
  failed" or something else. The `Node` class of `generate.py` starts one.
- The generators of haskoin-core make 1 to 5 inputs and outputs: counts of
  3 and 5 bytes are built by hand in `Kernel/ScanSpec.hs`.

## Not checked

- A big-endian processor, and one that faults on an unaligned read: the C
  reads byte by byte and through `memcpy`, and was run on x86-64 only.
