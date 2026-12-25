# The scanner of blocks

What to know before code scans blocks, or changes the scanner kernel
(`cbits/haskoin_indexer_scan.*`), its records (`Haskoin.Indexer.Scan.Record`)
or its binding (`Haskoin.Indexer.Kernel.Scan`). The C header says what the
kernel does and what it refuses.

## Using the scanner

- A whole chain: `Scan.Plan.filesOfChain`, `workerCount`, then
  `Scan.Chain.scanChain`. One file: `scanFile`, which reads into memory of
  the C heap, unmasks in place, scans in one call and checks each root.
- The scan of the ids returns the merkle root and does not compare it:
  `Scan.Totals.checkBlock` compares it with `header.merkle` of the map,
  because only the header of the map was proven by its hash. The scan with
  records gets the root in its job and compares it in C.
- The records of step 2: `Scan.Plan.firstTxNumbers chain` once, then
  `Scan.Chain.scanChainRecords workers folder numbers files sink report`.
  The sink gets each `Batch` of a file. One block: `scanBlockRecords`.
  The pure reference is `Scan.Reference.scanRecords`.
- The scan with records asks for the worst-case room of a block before it
  scans it, and returns at a block that does not fit: `withRecordScans`
  empties the arrays and calls again. No block is scanned twice.
- A funding, history or spend record is bytes with numbers most
  significant first, read and written byte by byte (`Scan/BuildRecord.hs`).
  A funding record holds the position of the output in its block, not its
  index in the transaction.
- A history record that is one of the last 8 of its transaction is left out:
  `HASKOIN_INDEXER_SCAN_REPEATS` in C and `withoutRepeats` of the reference
  hold the same 8. A spec that compares with the node takes `nub`. The C
  compares the scripts: the keys are written only when the walk has ended.
- `scanChainRecords` reports a refused undo record as a failed block. The
  doubts are settled one level up, in `Build.Scan` (`Build/Doubt.hs`).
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

- The walk computes no hash: ids and keys are given to a pair
  (`haskoin_indexer_sha256_pair_add`) and written later. Read one only after
  `haskoin_indexer_sha256_pair_finish`, which `scan_block` calls after its
  walk. The merkle tree and the comparison of the undo checksum follow it.
- A field added to a record changes three places together: the struct, its
  `_Static_assert` in the C file and the `Storable` instance.
- An array added to the records of the scan touches: the C header and its
  `_Static_assert`s (words of struct `records`), `scan_check.c` (`none` too),
  `Kernel/ScanRecords.hs` (`callKernel` offsets, `batchBlocks`, `copyRecords`,
  `capacityBytes`), `BlockRecords`, `Scan.Reference`, and the literals of
  `PlanSpec`, `ScanPlanSpec` and `ScanRecordsSpec`.
- `Refusal` is in the order of the C enum, from 1. Add to both at the end.
- The functions that read bytes are in `haskoin_indexer_parse.h`, which
  the writer of JSON (`haskoin_indexer_json.c`) includes too: a change of
  a rule there changes both. Its tests: `Kernel/JsonSpec`, `Web/TxsJsonSpec`.
- Inputs and outputs are stepped over in `skip_inputs` and `skip_outputs`
  only, and the records are written there when they get an emitter.
- A `Refusal` constructor must not share its name with a `Failure`
  constructor of `Scan.Totals`: hence `WrongRoot` beside `RootDiffers`.
- A test of a damaged undo record takes the map from the undamaged folder:
  the survey of the damaged copy ends the chain before the block.
- Bitcoin Core is the authority on the format, and a regtest node of one's
  own says whether it decodes a block: `submitblock` answers "Block decode
  failed" or something else. The `Node` class of `generate.py` starts one.
- The generators of haskoin-core make 1 to 5 inputs and outputs: counts of
  3 and 5 bytes are built by hand in `Kernel/ScanSpec.hs`.
- Token prefix of Bitcoin Cash: `token_prefix_size` in the C, only under
  the kind `HASKOIN_INDEXER_SCAN_TOKENS`. Check a change against
  haskoin-core: `KeyCases.tokenExamples` (literals), the `anyField`
  properties of `ScanRecordsSpec` (`anyField` is in `Scan.ScriptFields`),
  `RecordCases.tokensAgainstTheNode`.
- A name of the C header is a macro or an enum: `HASKOIN_INDEXER_SCAN_KEY`
  is the size of a key, so a new enum name must not reuse it.

## Measuring

- `bench/ScanChain.hs` is the benchmark `scan-chain`. `haskell-dev` does
  not compile it. In a copy of the sources: `stack build --bench
  --no-run-benchmarks`, then the binary of `stack path --dist-dir`, with
  `BLOCKS_FOLDER [--network N] [--workers N] [--memory SIZE] [--files A-B]`.
  `--records` scans with the records of step 2, and `--agree STEP` compares
  the kernel with the reference on one block in STEP.
- The smallest machine, simulated: `systemd-run --user --scope -p
  MemoryMax=8G -p MemorySwapMax=0 taskset -c 0-3 PROGRAM ... +RTS -N4`.
- `scan-chain` and step 2 read the node's files past the page cache
  (`Sediment.Drive.readFileStart`): cached pages do not make a run warm.
- A change of the reads or the scan of step 2, timed without writing 257
  GB: `scan-chain --records --files 5000-5499` (77 GB), about 25 s inside
  4 cores and 13.5 s on 24, with the pages of these files dropped first.
- The whole of mainnet (787 GB) takes 3 to 6 minutes and is more than the
  page cache holds, so each such run is a cold run. Its numbers at height
  978,160 are in `docs/design/first-build.md`, "What the build takes from the machine".

## Not checked

- A big-endian processor, and one that faults on an unaligned read: the C
  reads byte by byte and through `memcpy`, and was run on x86-64 only. The
  coder of the seen set at 8 bytes is in the same case: shifts of each
  byte, no cast to a wider pointer.
