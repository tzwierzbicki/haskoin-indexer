# The scanner of blocks

What to know before code scans blocks, or changes the scanner kernel
(`cbits/haskoin_indexer_scan.*`), its records (`Haskoin.Indexer.Scan.Record`)
or its binding (`Haskoin.Indexer.Kernel.Scan`). The C header says what the
kernel does and what it refuses.

## Using the scanner

- A whole chain: `Scan.Plan.filesOfChain`, `workerCount`, then
  `Scan.Chain.scanChain`. One file: `scanFile`, which reads into memory of
  the C heap, unmasks in place, scans in one call and checks each root.
- The kernel returns the merkle root and does not compare it:
  `Scan.Totals.checkBlock` compares it with `header.merkle` of the map,
  because only the header of the map was proven by its hash.
- `withBlockScans` frees the records when its action ends: the action must
  force all that it keeps (`evaluate . force`).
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

## Measuring

- `bench/ScanChain.hs` is the benchmark `scan-chain`. `haskell-dev` does
  not compile it. In a copy of the sources: `stack build --bench
  --no-run-benchmarks`, then the binary of `stack path --dist-dir`, with
  `BLOCKS_FOLDER [--network N] [--workers N] [--memory SIZE] [--files A-B]`.
- The smallest machine, simulated: `systemd-run --user --scope -p
  MemoryMax=8G -p MemorySwapMax=0 taskset -c 0-3 PROGRAM ... +RTS -N4`.
- A read of many GB leaves the files in the page cache: a second run is not
  a cold run.
- The whole of mainnet (787 GB) takes 3 to 6 minutes and is more than the
  page cache holds, so each such run is a cold run. Its numbers at height
  978,160 are in `architecture.md`, "What the build takes from the machine".

## Not checked

- A big-endian processor, and one that faults on an unaligned read: the C
  reads byte by byte and through `memcpy`, and was run on x86-64 only.
