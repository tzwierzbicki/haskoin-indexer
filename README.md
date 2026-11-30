# haskoin-indexer

An indexer of the Bitcoin chain for
[haskoin-wallet](https://github.com/jprupp/haskoin-wallet). It answers the
questions the wallet asks its server, with the routes and the JSON of
[Haskoin Store](https://github.com/jprupp/haskoin-store), and it has no
database.

The indexer keeps no copy of the chain. It reads the block and undo files of
a Bitcoin Core node on the same machine, and keeps flat arrays and sorted
files that say where things are.

## Status

This package is a skeleton. It builds, and its program prints its name and
its version. It does not index or serve anything yet.

The design is in [architecture.md](architecture.md): the files, the first
build, how the indexer follows the chain, the tests and the build order.

## Requirements

- A Bitcoin Core node on the same machine, not pruned.
- The C library `libsecp256k1`, which haskoin-core needs.

## Build

```console
$ stack build
$ stack test
```
