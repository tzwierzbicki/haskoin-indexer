# The settled files

What to know before work on a file of the index or on the modules of
`Haskoin.Indexer.Files`. The formats are in the module headers, and
`architecture.md`, "The settled files", says why.

## Using the formats

- Every module is pure, or pure over an abstract file as `BlockFiles` is.
  None opens a file of the disk: the first build and the server do.
- Byte order: the flat files (`Blocks`, `Txs`, `Spenders`) have the least
  significant byte first. The sorted files (`Txids`, `Address`) and their
  tables have the most significant first, so that bytes order as keys.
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

## Tests

- Hand-written address records are in `test/.../Files/Address/Cases.hs`.
- `test/Haskoin/Indexer/CountedFile.hs` is a file that counts its reads:
  use it to pin the cost of a lookup.

## Not checked

- The size of the address file (50 to 55 GB) is an estimate from counts,
  not a measure: no address file of mainnet was written yet.
- haskoin-store orders the unspent outputs of one transaction by the bytes
  of the output index, least significant first. The record gives them by
  rising position. The routes must decide which order they answer.
