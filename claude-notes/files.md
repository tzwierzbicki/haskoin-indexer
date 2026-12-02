# The settled files

What to know before work on a file of the index or on the modules of
`Haskoin.Indexer.Files`. The formats are in the module headers, and
`architecture.md`, "The settled files", says why.

## Using the formats

- Every module is pure, or pure over an abstract file as `BlockFiles` is.
  None opens a file of the disk: the first build and the server do.
- Byte order: the flat files (`Blocks`, `Txs`, `Spenders`, `UndoGroups`)
  have the least significant byte first. The sorted files (`Txids`,
  `Address`) and their tables have the most significant first, so that
  bytes order as keys.
- An address record from the records of step 2: `Address.Build.addressData`
  and `addressRecord`, with a test that says whether (transaction number,
  position) is unspent. The funding records must be sorted by their first
  20 bytes. `bucketRecords` does a bucket, `addressStream` the file.
- An unspent output holds its position in its block. `Txs.outputIndex`
  gives its index in the transaction, and `Blocks.outputNumber` its output
  number.
- The table of first keys of a sorted file: `Sorted.fixedKeys` takes one
  sorted part in memory, and `concatKeys` joins the tables of the parts.
- The records of one key are never in two blocks of a sorted file.
- A new file of the index touches: `Manifest` (line, `version`), the step
  that writes it and its marker, `Settled.Index` (open, count checked),
  `Follow.Fold` (append, and the cut of `undoStoppedFold`), and the
  literals of `FirstBuildSpec`, `FollowSpec` (`flatFiles`) and `IndexSpec`.
- To time a new file on mainnet without a build: a folder of links to the
  files of an index, the new file, and a manifest of the new version.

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

- Hand-written address records are in `test/.../Files/Address/Cases.hs`.
- `test/Haskoin/Indexer/CountedFile.hs` is a file that counts its reads:
  use it to pin the cost of a lookup.

## Not checked

- haskoin-store orders the unspent outputs of one transaction by the bytes
  of the output index, least significant first. The record gives them by
  rising position. The routes must decide which order they answer.
