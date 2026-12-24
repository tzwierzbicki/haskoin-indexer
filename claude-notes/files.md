# The settled files

What to know before work on a file of the index or on the modules of
`Haskoin.Indexer.Files`. The formats are in the module headers, and
`docs/design/settled-files.md`, "The settled files", says why.

## Using the formats

- Every module is pure, or pure over an abstract file as `BlockFiles` is.
  None opens a file of the disk: the first build and the server do.
- Byte order: the flat files (`Blocks`, `Txs`, `Spenders`, `UndoGroups`)
  have the least significant byte first. The sorted files (`Txids`,
  `Address`) and their tables have the most significant first, so that
  bytes order as keys. `IdTable` holds `encode` of each `TxHash`, as is.
- An address record from the records of step 2: `Address.Build.addressData`
  and `addressRecord`, with a test that says whether (transaction number,
  position) is unspent. The funding records must be sorted by their first
  20 bytes. `bucketRecords` does a bucket, `addressStream` the file.
- An output that pays to a public key has no address: `outputAddress` of
  haskoin-core answers `Nothing` for it. It has no place in the address file.
- An unspent output holds its position in its block. `Txs.outputIndex`
  gives its index in the transaction, and `Blocks.outputNumber` its output
  number. Bit 63 of a funding amount is the unspent mark of step 4, bit 62
  the token mark, bits 51 to 61 the index plus one (`Scan.OutputIndex`):
  `Tokens.withoutMark` drops them in every sum, `Output` keeps them.
- The table of first keys of a sorted file: `Sorted.fixedKeys` takes one
  sorted part in memory, and `concatKeys` joins the tables of the parts.
- The records of one key are never in two blocks of a sorted file.
- A new file of the index touches: `Manifest` (its line; `Follow.Join`
  carries it), `Build.Step.indexFiles`, `FirstBuild.manifestOf` and
  `indexSizes`, `Settled.Index`, `Follow.Fold` (append, and the cut of
  `undoStoppedFold`), and the literals of `FirstBuildSpec`, `FollowSpec`
  (`flatFiles`, `foldedNames`) and `IndexSpec`.
- A flat file that a fold appends takes its records from the tip layer:
  a field of `Scan.Summary` and of `Layers.Tip.TipBlock`, and a part of
  the stored summary (`Follow.Summaries`, both `encodeSummary` and
  `decodeSummary`). `FollowSpec`, "a fold that stops", checks the cut.
- To time a new file on mainnet without a build: a folder of links to the
  files of an index, the new file, and a manifest with its line.
- A new line of the manifest keeps version 1 until the first release: an
  index of before then fails to decode, `firstBuild` takes it for a
  manifest cut short, and the program builds again in the same folder,
  with no word of why (tried on regtest with the line `ids`).
- A new record size, kept at version 1: the line names it (`spenders
  spenders.dat 6`), `decodeSummary` refuses stored parts of another
  length, and the marker of step 2 (`ScanFiles`) holds the spend record's
  size, so that files of an older build are never joined.
- A new field in a record of the same size (`minted` of `blocks.dat`): a
  word on its line, a new magic in `Follow.Summaries` (kept summaries hold
  the old record), and the size of `BlockResult` in the marker of step 2.
- Code that knows the record of `spenders.dat`, beside `spenderSize`:
  the spend kernel in C with `Kernel.Spend`, `Build.UnspentBits`,
  `Follow.Fold`, `FirstBuild.indexSizes`, `SpendersPlan`, `ScanPlan` and
  `bench/check/totals_check.c`.
- `loadKeys` in `Sediment.Run` checked the table through lists that two
  checks shared: 0.5 GB held while the index opened. Walk numbers.

## Speed of the address records

- A record is written with `Record.Sized` (pokes, no builder) and read
  with `Vlq.vlqAt`. A loop over its numbers allocates nothing only when
  a step returns through a continuation or a strict record (`Record.Block`):
  a pair or an `Either` is a heap value per number. Look for `I#` in it.
- The layout is written in three places: `encodeRecord`, the join's
  `splitBase` and `encodeParts`, and `recentAsBase`. Properties of
  `JoinSpec` and `RecordSpec` compare the last two with `encodeRecord`.
- `Sorted.editPart` puts records into a part, for the join and the fold.
  It stays `INLINE`: the walk of a fold allocated twice as much without.
  It tests for the record of a key in one `if`: a `let` that two branches
  share is a thunk per record, 18 % more allocation in a join.
- Cost of one call: a throwaway program with `setAllocationCounter`, a
  loop of calls on inputs that vary, built with `-fno-full-laziness`:
  else GHC computes the call once.

## Tests

- The SHA-256 of each file of the index is pinned (`RegtestIndex.sameBytes`):
  `FirstBuildSpec` for Bitcoin and Bitcoin Cash, `FollowSpec` after folds
  and a join. A failure is a regression unless a change of format was
  decided: then do as `sameBytes` says. A new file adds its digest there.
- Hand-written address records are in `test/.../Files/Address/Cases.hs`.
- `test/Haskoin/Indexer/CountedFile.hs` is a file that counts its reads:
  use it to pin the cost of a lookup.
- A lookup has two paths: the kernel (`Kernel.Lookup`, by `kernelOr` of
  `Settled.Index`) when the page is in memory, else `findAddress` or
  `candidates`. A counted index has `direct = Nothing` and takes the second
  one only.
- A kernel reads through a descriptor of its core (`Kernel.Descriptors`): one
  for all cost 40 % more a read on 4 cores. A `dup` shares the count.
- A change of the start of an address record changes `findAddress` and
  `cbits/haskoin_indexer_lookup.c`: `Kernel.LookupSpec` compares them.
- The outputs of `addressDatas` (fewer than 100) all fit in the 4,096 bytes
  that `findAddress` reads: a lookup of them never reads the list. A test
  that must reach the reads of `unspentRank` takes `longUnspentDatas` or
  `manyUnspent` of `Cases`.
