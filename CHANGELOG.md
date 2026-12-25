# Changelog
All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](http://keepachangelog.com/en/1.0.0/)
and this project adheres to [Semantic Versioning](http://semver.org/spec/v2.0.0.html)

## [Unreleased]

### Added
- Checksums (XXH64) of the sorted files of the index and of their tables of
  first keys, in the manifest. A fold and a join compare the files that they
  read with them first, and write nothing from a damaged file. A damaged
  file, of the index or of a wallet index, ends the program with a line
  that names it and the exit code 78 (`EX_CONFIG`), on which a service
  manager should not start it again. An index of before has none. A whole
  index is built again at the next start, which first deletes its old files
  and keeps the folder of the node. A wallet index is refused with the exit
  code 78 and a line that says how to build it again with its accounts.
- `--check-database`: compares these files with their checksums, prints each
  damaged file, and ends with 0 when all are sound; it starts no node and is
  safe beside a running indexer. The flat files, which each fold changes,
  have no checksum and are not covered. In a folder of wallet mode it
  checks the wallet index of the live generation.

### Changed
- Faster first build: 385 seconds in place of 501 for mainnet of Bitcoin on
  24 cores, with the same memory. It hashes two messages at once with the SHA
  instructions of x86-64, makes the checksums of its files while it writes
  them, and writes a third less into its temporary files. So it needs 265 GB
  of room at its peak, in place of 338.
- Faster first sync of wallet mode, with less memory: 13 minutes in place of
  21 for three accounts on mainnet of Bitcoin, a fifth less processor time,
  and 470 MB of memory on average in place of 687. The sync no longer stands still for
  up to 40 seconds while it joins files.
- Faster answers: balances, unspent outputs and transactions of addresses,
  blocks and `/health` take less processor time and less memory. The JSON
  keeps its bytes.
- Answers in gzip, which haskoin-wallet asks for, take a sixth of the
  processor time to compress and are about 10 % smaller. An answer of up to
  1 MiB in gzip says its length.
- Answers about blocks come from the index alone, without the block files
  of the node, in half the processor time.
- Full transactions, asked by their ids or as those of a block, are written
  from the bytes of the node's files by a kernel in C. Those of a block take
  a third of the processor time and of the memory. Those asked by their ids
  are read by a kernel too, and take 40 to 50 % less processor time.
- Balances, raw transactions and the other questions that look a key up take
  a quarter to 40 % less processor time.
- Answers whose files are not in the memory of the system, as most on
  mainnet, take a fifth to two thirds less processor time, and lists of 100
  come 15 to 90 % faster: the reads of a question wait for the drive
  together, and no longer on a thread each.
- Pages of the transactions and of the unspent outputs of addresses are read
  and written by a kernel in C, in a fifth to a half of the processor time
  and a tenth to a half of the memory. An index with a recent file of each
  kind keeps up to 64 files open in place of 8.
- With many clients at once, the questions with large answers share the
  cores evenly, and a question splits its work only over cores that are
  free: up to a fifth more answers.
- The first build makes the checksums of its two largest sorted files while
  it writes them, and no longer reads these files back from the drive.
- The package links haskoin-core 5 and haskoin-client, which holds the
  types and the JSON of the answers, and reads and writes its files and all
  its JSON with bytewise. The parts of the index files that know nothing of Bitcoin are
  in the library sediment, which haskoin-store uses too. `stack.yaml` pins
  these libraries by commit until they are on Hackage.
- **Breaking, for a program that embeds the library:** the networks of
  `Haskoin.Indexer.Embedded` are typed, as in haskoin-core 5. `Settings`
  is `Settings n`, with `network :: Network n`
  ([Using the indexer as a library](https://github.com/tzwierzbicki/haskoin-indexer/blob/master/docs/library.md)).

### Fixed
- Under a memory limit, as in a container or a systemd unit of 8 GB, the
  first build of mainnet no longer runs out of memory without
  `--build-memory`: the cached pages of files count as memory that is free.

## [0.1.0] - 2026-12-20

### Added
- A server for haskoin-wallet, in the place of haskoin-store, with no
  database. It answers the routes of haskoin-store that haskoin-wallet
  asks, with the same parameters, the same JSON, the same errors and the
  same status codes as Haskoin Store 3
  ([Routes](https://github.com/tzwierzbicki/haskoin-indexer/blob/master/docs/routes.md)).
- An index built from the block and undo files of the node on the same
  machine: flat arrays and sorted files, with no copy of the chain. The
  first build of mainnet of Bitcoin takes about 12 minutes inside 4 cores
  and 8 GB. A stop at any point keeps the work done, and the next start
  goes on from there.
- Bitcoin (`btc`, `btctest4`, `btcreg`) on Bitcoin Core 32.1, and Bitcoin
  Cash (`bch`, `bchtest4`, `bchreg`) on Bitcoin Cash Node 29.2.0, with
  CashAddr, CashTokens and the one-minute blocks of May 2027. The indexer
  warns of another release of the node, and refuses a node of the other
  chain or of another network.
- A node that the indexer runs, by default. The indexer starts it, waits
  for its download of the chain, and stops it. When the machine has no
  `bitcoind`, the indexer asks, then downloads the node and checks its
  SHA-256. On Linux with Landlock, the node may write only in its own folder.
  `--node` gives a node that you run instead.
- Wallet mode (`--wallet`, with a file of output descriptors or the
  export of `hw`): an index of the accounts of one wallet only, about
  7.5 GB on mainnet for three accounts, on a node that deletes each block once the indexer
  has read it. A later start can add accounts, and `--new-sync`
  reads the whole chain again.
- The indexer follows the node's new blocks and reorganisations, and its
  mempool, through RPC and ZeroMQ, and joins them into every answer by
  the rules of haskoin-store. A start after the first takes 0.8 to 1.8
  seconds on mainnet.
- `POST /transactions` publishes a transaction through the node's RPC,
  with the answers of haskoin-store.
- `/health` in the format of Haskoin Store 3: the state of the service,
  the node, the blocks, the mempool and, in wallet mode, the wallet.
- Compressed answers (zstd or gzip) for a client of another machine that
  asks for them, as Haskoin Store 3 sends them.
- Bounds on the size of a request and on the requests answered at once,
  with 429 when the server is busy
  ([Limits](https://github.com/tzwierzbicki/haskoin-indexer/blob/master/docs/routes.md#limits)).
- Locks: one indexer at a time on the folder of an index, on the folder
  of the node that it runs, and on a folder of temporary files.
- `Haskoin.Indexer.Embedded`, the interface of a program that runs a
  wallet index of its own, as haskoin-wallet does: set up, run, delete an
  index, and ask for a new first sync, with typed failures
  ([Using the indexer as a library](https://github.com/tzwierzbicki/haskoin-indexer/blob/master/docs/library.md)).

### Known limits
- `POST /transactions` accepts no parameter. It refuses `protect=true` of
  haskoin-store 3.0.0, the refusal of a transaction that would leave coins
  on an address whose key is exposed, with 400 `Unknown parameter:
  protect`, and publishes nothing. Support will come with the release of
  haskoin-wallet that sends this parameter.
- The server does not limit how many finished answers wait for slow
  clients. A page of 200,000 unspent outputs takes about 57 MiB while it
  waits. Put a server that clients you do not trust can reach behind a
  reverse proxy that buffers the answers and limits the connections
  ([Who can reach the server](https://github.com/tzwierzbicki/haskoin-indexer/blob/master/docs/running.md#who-can-reach-the-server)).
