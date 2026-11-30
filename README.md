# haskoin-indexer

An indexer of the Bitcoin chain for
[haskoin-wallet](https://github.com/jprupp/haskoin-wallet). It answers the
questions the wallet asks its server, with the routes and the JSON of
[Haskoin Store](https://github.com/jprupp/haskoin-store), and it has no
database.

The indexer keeps no copy of the chain. It reads the block and undo files of
a Bitcoin Core node on the same machine, and keeps flat arrays and sorted
files that say where things are.

- [Status](#status)
- [Requirements](#requirements)
- [Build](#build)
- [Run](#run)
- [Options](#options)
- [Routes](#routes)
- [Limits](#limits)
- [Messages](#messages)

## Status

The indexer builds its index from the files of a Bitcoin Core node,
follows the blocks that the node writes to its files, and answers the
routes of haskoin-store that haskoin-wallet asks, up to the best block of
the node.

It has no connection to the node yet. So it has no mempool, and it cannot
publish a transaction. Its `/health` says so, and haskoin-wallet does not
sync with it yet: a sync needs the transactions that no block holds yet.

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

## Run

The program `haskoin-indexer` has one command. The first start builds the
index from the files of the node. For mainnet this took 7.5 minutes on a
machine of 24 cores with a drive of flash, and 13 minutes inside 4 cores
and 8 GB of the same machine. The index holds the blocks up to 100 below
the best block of the node. Each start then opens the index, and reads
the blocks of the node's files above it into memory: on mainnet, 8 to 30
seconds, and up to 40 when it writes blocks into its files at the same
time. Then the program answers requests, and looks at the node's files
every 5 seconds for new blocks, until it gets SIGINT (Ctrl-C) or SIGTERM.

A first start on a regtest node whose data folder is `node`:

```console
$ haskoin-indexer --net btcreg --node node --dir index
Building the index in index from the block files in node/regtest/blocks.
This takes a while. If the program stops, the next start goes on from the last step done.
Read the list of the node's blocks in 0.0 s: the index takes blocks 0 to 140.
The build may use 24 cores and 27.3 GiB of memory.
Step 1 of 4: reading the blocks.
Step 1 of 4 done in 0.1 s.
Step 2 of 4: finding the input that spends each output.
Step 2 of 4 done in 0.0 s.
Step 3 of 4: sorting the ids of the transactions.
Step 3 of 4 done in 0.0 s.
Step 4 of 4: sorting the addresses.
Step 4 of 4 done in 0.0 s.
The index is complete: blocks 0 to 140, in 0.1 s.
Opening the index and reading the node's newer blocks.
Serving blocks 0 to 240 on 127.0.0.1:3000 with 4 cores.
It follows the node's block files, but has no connection to the node yet: it has no mempool, and cannot publish a transaction.
```

The times, the cores and the memory are those of the machine. A step of
more than a few seconds also says how far it is, at each tenth: `Step 1 of
4: 40%.` The index holds blocks 0 to 140, and the program serves the 100
blocks above them from memory.

Then, from another terminal:

```console
$ curl 'http://127.0.0.1:3000/address/balances?addresses=mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx'
[{"address":"mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx","confirmed":5999989223,"unconfirmed":0,"utxo":4,"txs":260,"received":8549861723}]
$ curl 'http://127.0.0.1:3000/address/balances'
{"error":"user-error","message":"Missing parameter addresses"}
```

Ctrl-C stops the server:

```console
^CStopping.
Stopped.
```

A stop during the first build keeps what the build did. The next start goes
on from the last step that the build completed. A stop while the indexer
writes blocks into its files, which it does about once a day, leaves
files that the next start repairs.

While it serves, the indexer writes on its standard error a line for each
change of the chain, such as `Block 241 joined the chain.`: "Messages"
lists the lines.

On mainnet, the questions that haskoin-wallet asks at a sync of a wallet
of 5,000 addresses took about a second in all, inside 4 cores and 8 GB:
`architecture.md` gives each measure, in "Through HTTP".

## Options

| Option | Default | What it gives |
|---|---|---|
| `--net NAME` | `btc` | The network of the node: `btc`, `btctest4` or `btcreg`, the names of haskoin-store |
| `--node DIR` | `~/.bitcoin` | The data folder of the node, or its `-blocksdir`. The block files are in `DIR/blocks` for `btc`, `DIR/testnet4/blocks` and `DIR/regtest/blocks` for the others |
| `--dir DIR` | `~/.haskoin-indexer/NAME` | The folder of the index: 95 GB for mainnet in November 2026 |
| `--temp DIR` | the folder of the index | The folder of the temporary files of the first build. A folder on another drive takes most of the writes away from the drive of the index |
| `--host ADDRESS` | `127.0.0.1` | The address to listen on: `*` for every address of the machine |
| `--port PORT` | `3000` | The port to listen on, the one of haskoin-store |
| `--build-memory SIZE` | half of the memory available | The memory that the first build may use: bytes, or MiB and GiB with `M` and `G`, such as `8G` |
| `--cores N` | `4` | The cores that answer requests and follow the chain, at most those of the machine. The first build and the start of the follower use all of them |
| `--version` | | Prints the version |
| `--help` | | Prints the options |

`--cores` is 4 by default because more cores made the common answers
slower: on mainnet, through HTTP, the transactions of a block of 6,000
took 80 to 110 ms with 4 cores and 110 to 220 ms with 24, and the balances
of a wallet of 5,000 addresses 55 ms and 80 to 90 ms. Lists of 200,000
items were faster with 24 cores: 0.9 s against 1.1 s.

## Routes

The routes are those of haskoin-store that haskoin-wallet asks, with the
same parameters, the same JSON and the same errors. A route that takes a
list also takes it under `POST`, in a form
(`Content-Type: application/x-www-form-urlencoded`), as haskoin-store does.

| Route | Parameters |
|---|---|
| `GET /block/best` | `notx` |
| `GET /block/heights` | `heights`, `notx` |
| `GET /block/latest` | `notx` |
| `GET /transactions/block/HASH` | |
| `GET /transactions` | `txids` |
| `GET /transactions/raw` | `txids` |
| `GET /address/balances` | `addresses` |
| `GET /address/ADDRESS/transactions` | `limit`, `offset`, `height` |
| `GET /address/unspent` | `addresses`, `limit`, `offset`, `height` |
| `GET /health` | |
| `POST /transactions` | the transaction in hex, in the body |

Until the indexer has a connection to its node, two routes answer what
haskoin-store answers when it has no connection to the network:

- `GET /health` answers 503: no peer. The best block and its age are
  those of the node's files, and a warning in the answer says that the
  indexer has no mempool and cannot publish a transaction.
  haskoin-wallet refuses a server whose health fails: a sync needs the
  transactions that no block holds yet, and it would mark them dead.
- `POST /transactions` answers 500, a server error, for a transaction
  that no block holds, and the id of the transaction for one that a
  block holds.

The other routes of haskoin-store answer 404. The answers differ from those
of haskoin-store in a few cases, which `architecture.md` lists under
"Decisions for you", decision 4.

## Limits

| Limit | Value | Error |
|---|---|---|
| Items of a list when no `limit` is given | 100 | |
| Items of a list, also for `limit=0` | 200,000 | |
| `offset` | 50,000 at most | 400, `offset exceeded: 50001 > 50000` |
| Addresses of a request, and heights of `/block/heights?notx=true` | 200,000 | 400, `Too many values for parameter addresses: 200001 > 200000` |
| Ids of `/transactions` and of `/transactions/raw`, and heights of `/block/heights` with the ids of the transactions | 5,000 | 400, as above |
| Bytes of a form | 16 MB: 80 for each of 200,000 items | 413, `request-too-large` |
| Bytes of a transaction to publish | 8,004,096: twice the longest transaction in hex, and 4,096 | 413 |
| Requests answered at once | 100 | A request that waits more than a second for its turn: 429, `{"error":"server-busy"}`, `Retry-After: 1` |

The first four are the defaults of haskoin-store. haskoin-store does not
bound the items that a request names.

## Messages

The program prints these lines on its standard output:

| Line | When |
|---|---|
| `Building the index in DIR from the block files in BLOCKS.` | The first start |
| `This takes a while. If the program stops, the next start goes on from the last step done.` | The first start |
| `Read the list of the node's blocks in TIME: the index takes blocks 0 to HEIGHT.` | The build has read where each block is |
| `The build may use N cores and SIZE GiB of memory.` | The build has read the machine |
| `The build reads the blocks again: the node's files no longer hold the chain that it read.` | A build that goes on finds another chain |
| `The build reads the blocks again: the node's files hold the blocks at other places.` | The node has written its files again |
| `The build reads the blocks again: a temporary file that a step needs is gone.` | A temporary file was deleted |
| `Step N of 4: WHAT.` | A step starts: `reading the blocks`, `finding the input that spends each output`, `sorting the ids of the transactions`, `sorting the addresses` |
| `Step N of 4: P%.` | A tenth more of a step is done, when the last line is 5 seconds old |
| `Step N of 4 done in TIME.` | A step is done |
| `The index is complete: blocks 0 to HEIGHT, in TIME.` | The build is done |
| `Opening the index and reading the node's newer blocks.` | Each start, after the build |
| `Serving blocks 0 to HEIGHT on ADDRESS:PORT with N cores.` | The server listens; HEIGHT is the best block of the node's files |
| `It follows the node's block files, but has no connection to the node yet: it has no mempool, and cannot publish a transaction.` | The server listens |
| `Stopping.` | A signal stops the program |
| `Stopped.` | The program ends after a signal |

It prints these on its standard error, and ends with the exit code 1:

| Line | Why |
|---|---|
| `No block files in BLOCKS: give the data folder of a Bitcoin Core node of NET with --node.` | No `blk*.dat` in the folder of the block files |
| `The build stopped: WHY.` | The first build failed; WHY says how |
| `Cannot open the index: WHY.` | A file of the index is missing or does not match the manifest |
| `The index in DIR is not one of the network NET: its first block is another.` | The index was built for another network |
| `Cannot follow the chain: WHY` | The follower cannot go on, at the start or while it serves; the server stops first |
| `Cannot serve on ADDRESS:PORT: WHY.` | The address or the port cannot be used |

`Cannot follow the chain` ends the program for a reason that no later try
can mend. When WHY ends with `Build the index again.`, the node
reorganised deeper than the 100 blocks that the indexer keeps in memory,
or the node's files no longer hold the blocks of the index, as after a
reindex. The indexer does not delete its index by itself: to build it
again, delete the folder of the index, or give another with `--dir`, and
start the indexer. For other reasons, such as files of the node that were
replaced, a new start checks the files again.

While it serves, it writes these lines on its standard error:

| Line | When |
|---|---|
| `Block HEIGHT joined the chain.`, `Blocks FIRST to LAST joined the chain.` | The node's files hold new blocks of the best chain |
| `Blocks FIRST to LAST left the chain.` | The node reorganised: these blocks are no longer in the best chain |
| `The blocks up to HEIGHT are settled in the files of the index.` | The indexer wrote 144 blocks from memory into its files, about once a day |
| `The indexer cannot follow the chain now, and tries again later: WHY` | A failure that may pass, such as a read that the system refused; the indexer tries again a minute later, and answers from the blocks it has meanwhile |
| `METHOD TARGET: WHY` | A request failed on the side of the server |

A request fails on the side of the server when a file of the index holds
what cannot be right: the client gets a server error, which names no
file. A transaction to publish is another case: `POST /transactions:
cannot publish transaction TXID: the indexer has no connection to its
node`.
