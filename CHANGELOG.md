# Changelog
All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](http://keepachangelog.com/en/1.0.0/)
and this project adheres to [Semantic Versioning](http://semver.org/spec/v2.0.0.html)

## [Unreleased]

### Added
- Readers of the block files, the undo files and `xor.dat` of a Bitcoin Core
  node, and the map of the chain that they give: the main chain, the place
  of each block and of its undo record.
- Scanner of blocks in C: where each transaction is, its sizes, its counts
  of inputs and outputs and its id, with the merkle root of the block as
  the proof.
- Scan of the whole main chain, several block files at once, with each
  block checked against its merkle root.
- Scanner writes the records of the first build: the places and ids of the
  transactions, the spends, and the fundings and histories by address key,
  with the fees of each block, from the block and undo files.
- Step 2 of the first build writes its files: the records go to bucket
  files through a router kernel in C, inside a memory budget, with a marker
  when the step is complete.
- Step 3 of the first build writes the table of blocks, the file of
  spenders and one bit for each unspent output, with every spend checked
  against the chain, through a join kernel in C.
- Step 4 of the first build writes the address file and its table of
  first keys: one record for each address, with its balance, its unspent
  outputs and its history.
- Step 5 of the first build writes the sorted file of transaction ids and
  its table of first keys, with no temporary file.
- Formats of the files of the index, with their writers and readers: the
  table of blocks, the flat arrays of transactions and spenders, the
  sorted file of transaction ids, the address file and the manifest.
- Sort kernel in C for the first build: a radix sort in place of
  fixed-size records by a key of bytes.
- SHA-256 with the SHA instructions of x86-64 processors, and in plain C on
  the others.
