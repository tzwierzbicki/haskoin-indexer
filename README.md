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

The indexer builds its index from the files of a Bitcoin Core node, and
answers the routes of haskoin-store that haskoin-wallet asks, from the
blocks of that index.

It does not follow the chain yet. The index ends 100 blocks below the best
block that the node had when the index was built, and it stays there. The
indexer has no mempool, and it cannot publish a transaction. Its `/health`
says so, and haskoin-wallet does not sync with it yet.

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
and 8 GB of the same machine. A start after that opens the index in about
a second. Then the program answers requests until it gets SIGINT (Ctrl-C)
or SIGTERM.

A first start on a regtest node whose data folder is `node`:

```console
$ haskoin-indexer --net btcreg --node node --dir index
Building the index in index from the block files in node/regtest/blocks.
This takes a while. If the program stops, the next start goes on from the last step done.
Read the list of the node's blocks in 0.0 s: the index takes blocks 0 to 140.
The build may use 24 cores and 25.6 GiB of memory.
Step 1 of 4: reading the blocks.
Step 1 of 4 done in 0.0 s.
Step 2 of 4: finding the input that spends each output.
Step 2 of 4 done in 0.0 s.
Step 3 of 4: sorting the ids of the transactions.
Step 3 of 4 done in 0.0 s.
Step 4 of 4: sorting the addresses.
Step 4 of 4 done in 0.0 s.
The index is complete: blocks 0 to 140, in 0.1 s.
Serving blocks 0 to 140 on 127.0.0.1:3000 with 4 cores.
The indexer does not follow the chain yet: it answers from these blocks only.
```

The times, the cores and the memory are those of the machine. A step of
more than a few seconds also says how far it is, at each tenth: `Step 1 of
4: 40%.`

Then, from another terminal:

```console
$ curl 'http://127.0.0.1:3000/address/balances?addresses=mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx'
[{"address":"mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx","confirmed":6049871723,"unconfirmed":0,"utxo":258,"txs":258,"received":6049871723}]
$ curl 'http://127.0.0.1:3000/address/balances'
{"error":"user-error","message":"Missing parameter addresses"}
```

Ctrl-C stops the server:

```console
^CStopping.
Stopped.
```

A stop during the first build keeps what the build did. The next start goes
on from the last step that the build completed.

On mainnet, the questions that haskoin-wallet asks at a sync of a wallet
of 5,000 addresses took under a second in all, inside 4 cores and 8 GB:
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
| `--cores N` | `4` | The cores that answer requests, at most those of the machine. The first build uses all of them |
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

Until the indexer follows the chain, two routes answer what haskoin-store
answers when it has no connection to the network:

- `GET /health` answers 503: no peer, and a last block that is old. A
  warning in the answer says that the indexer serves the blocks of its
  first build only.
- `POST /transactions` answers 500, a server error, for a transaction
  that no block of the index holds, and the id of the transaction for
  one that a block holds.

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
| `Serving blocks 0 to HEIGHT on ADDRESS:PORT with N cores.` | The server listens |
| `The indexer does not follow the chain yet: it answers from these blocks only.` | The server listens |
| `Stopping.` | A signal stops the server |
| `Stopped.` | The program ends after a signal |

It prints these on its standard error, and ends with the exit code 1:

| Line | Why |
|---|---|
| `No block files in BLOCKS: give the data folder of a Bitcoin Core node of NET with --node.` | No `blk*.dat` in the folder of the block files |
| `The build stopped: WHY.` | The first build failed; WHY says how |
| `Cannot open the index: WHY.` | A file of the index is missing or does not match the manifest |
| `The index in DIR is not one of the network NET: its first block is another.` | The index was built for another network |
| `Cannot serve on ADDRESS:PORT: WHY.` | The address or the port cannot be used |

While it serves, it writes a line on its standard error for each request
that failed on its side: the request, then why. A file of the index that
holds what cannot be right is one reason; the client gets a server error,
which names no file. A transaction to publish is another: `cannot publish
transaction TXID: the indexer has no connection to its node`.
