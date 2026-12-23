# Configure a node that you run

With `--node DIR`, the indexer runs no node. It reads the files of your
node, asks its RPC, and listens to its ZeroMQ notifications. This section
sets up such a node from nothing.

## The version

The indexer is checked against Bitcoin Core 32.1, and against no other
release. It reads the node's block files (`blk*.dat`), its undo files
(`rev*.dat`) and `xor.dat`, whose formats are internal to Bitcoin Core: a
release may change them without notice. The readers are tested on files
that Bitcoin Core 32.1.0 wrote (`test/data/regtest/README.md`). A version
32.1.x counts as 32.1.

The indexer asks the node its version at its start and every 10 seconds
while it serves. When the node is another release, or is not Bitcoin
Core, the indexer writes one line on its standard error, such as `The node
is Bitcoin Core 33.0.0, and the indexer is checked against Bitcoin Core
32.1 only. …` ([Messages](messages.md)), and goes on. The index could then be wrong, or
the indexer could stop on files that it cannot read. The line comes once
for each version that the node gives, such as after an upgrade of the
node. `/health` does not change for it.

An indexer of Bitcoin refuses a node of Bitcoin Cash. Bitcoin Cash Node
keeps the data folder, the ports and the formats of the files of Bitcoin
Core, and its chain is the chain of Bitcoin up to block 478,558: the
indexer would read its files as those of Bitcoin. So, at its start, a node
that names itself Bitcoin Cash Node stops the indexer, with `The node at
URL is Bitcoin Cash Node VERSION, and --net NET is Bitcoin: …`. An indexer
of Bitcoin Cash refuses a node of Bitcoin Core the same way. A node whose
RPC does not answer at the start is asked its name every second while the
indexer serves, and the same line then stops the indexer, after `Cannot
follow the chain: `. On regtest, the files of both programs are alike, so
until the RPC answers the indexer serves the files of such a node. A node
of another name gets the warning above, and the indexer goes on. On
mainnet, the first build and each start also check the block files,
whatever the node says of itself: they refuse files whose block 478,559
is the first block of Bitcoin Cash, with `The block files in BLOCKS hold
the chain of Bitcoin Cash: …` ([Messages](messages.md)), and an indexer of Bitcoin Cash
refuses files of Bitcoin the same way. A node below that height
holds the blocks of both chains, and passes: the first start after it
reaches that height refuses it. On testnet4, each record of the files
starts with magic bytes of its own on each chain, and each start refuses
files of the other network before it builds or opens the index: `The
node's block files start with the magic bytes of NAMES, and --net is NET:
…`.

The version of the node that runs:

```console
$ bitcoin-cli -testnet4 getnetworkinfo | grep -E '"(version|subversion)"'
  "version": 320100,
  "subversion": "/Satoshi:32.1.0/",
```

## One network

For a node of mainnet, `~/.bitcoin/bitcoin.conf` needs this line:

```
zmqpubsequence=tcp://127.0.0.1:28332
```

The node then announces each new block and each change of its mempool on
that address. The other settings that the indexer needs are the defaults of
Bitcoin Core:

- The RPC is on: `server=1` is the default of `bitcoind`. Only the
  program with a window, `bitcoin-qt`, needs the line.
- The node is not pruned. The index keeps no copy of the blocks: it keeps
  the place of each block and transaction in the node's files, and reads
  them there for every answer. The first build reads every block, from the
  first one, and stops on a pruned node.
- Nothing to set for the XOR mask of the block files: the node writes its
  key in `xor.dat` beside the block files, and the indexer reads it there.
  A node started with `blocksxor=0` has a key of zeros, which the indexer
  reads too.

The indexer needs no other line. `txindex=1` is of no use to it: it asks
the RPC for the transactions of the mempool only. `coinstatsindex=1` is of
no use to it either: only the check of the totals of an index against the
node, `bench/check/totals_check.c`, needs it, for `gettxoutsetinfo none
HEIGHT`.

## Two networks on one machine

Two nodes on one machine, here mainnet and testnet4, share one
`bitcoin.conf` with a section for each network:

```
server=1
coinstatsindex=1

[main]
zmqpubsequence=tcp://127.0.0.1:28332

[testnet4]
zmqpubsequence=tcp://127.0.0.1:48330
```

The node of testnet4 starts with `bitcoind -testnet4`, and the indexer with
`--net btctest4`. Two traps:

- A `zmqpubsequence` line above the sections applies to every network, as
  most lines do there. The two nodes then want the same address, and the
  node that starts second runs without notifications, with no error:
  `getzmqnotifications` answers `[]`, and the indexer says `The node
  publishes no ZeroMQ sequence notifications, …`. Put the line of each
  network in its section, with a port of its own. The line that this
  message suggests names port 28332: beside a node of mainnet that has it,
  give the other network another port.
- A node that listens for peers, with no `bind` line, also listens on
  127.0.0.1 on the port above its peer port, for peers that come through
  Tor: 8334 on mainnet, 48334 on testnet4, 18445 on regtest. ZeroMQ must
  not take that port: the node takes it for ZeroMQ first, then cannot
  listen, and stops at its start with `Unable to bind to 127.0.0.1:48334
  on this computer. Bitcoin Core is probably already running.` in its
  `debug.log`. The ports of the RPC (8332, 48332, 18443) and of the peers
  (8333, 48333, 18444) are taken too.

## The data folder and `-blocksdir`

`--node DIR` names the data folder of the node: `--node ~/.bitcoin` for
the default folder of Bitcoin Core. The indexer reads the block files in `DIR/blocks` for mainnet, and in
`DIR/testnet4/blocks` and `DIR/regtest/blocks` for the others, as Bitcoin
Core places them. It reads the cookie of the RPC in `DIR/.cookie`,
`DIR/testnet4/.cookie` and `DIR/regtest/.cookie`.

A node started with `-blocksdir=BLOCKSDIR` keeps its block files in
`BLOCKSDIR/blocks`, `BLOCKSDIR/testnet4/blocks` and so on: give `--node
BLOCKSDIR`. The cookie stays in the data folder, where the indexer then
does not look: give the RPC a user and a password, as below.

## The RPC and the user

The indexer reaches the RPC of a node that you run at
`http://127.0.0.1:8332`, 48332
for testnet4 and 18443 for regtest, with the cookie that the node writes
in its data folder at each start. Bitcoin Core makes its files readable by
their owner alone: the cookie, the block and undo files, and `xor.dat`
are `-rw-------`. So the indexer must run as the user that runs the node.

When `bitcoin.conf` sets `rpcpassword`, the node writes no cookie: give
`--node-rpc http://USER:PASSWORD@127.0.0.1:8332`, with the port of the
network. `rpcauth` lines leave the cookie on.

The node must be on the same machine, as the indexer reads its files. The
indexer connects to the address of the notifications that the node names
(`getzmqnotifications`); it reaches `0.0.0.0` and `*` at `127.0.0.1`.

## Check the node

The node is ready when `blocks` equals `headers`, `initialblockdownload` is
`false`, and `pruned` is `false`:

```console
$ bitcoin-cli -testnet4 getblockchaininfo
{
  "chain": "testnet4",
  "blocks": 164179,
  "headers": 164179,
  "bestblockhash": "000000002e7592a6c6f6c936592c97e436d49c61ee79c0610a0e3690bfd609e1",
  "bits": "1d00ffff",
  "target": "00000000ffff0000000000000000000000000000000000000000000000000000",
  "difficulty": 1,
  "time": 1796095646,
  "mediantime": 1796089641,
  "verificationprogress": 1,
  "initialblockdownload": false,
  "chainwork": "000000000000000000000000000000000000000000001016963413ce0d903856",
  "size_on_disk": 13727926390,
  "pruned": false,
  "warnings": [
  ]
}
```

It publishes the notifications that the indexer needs when
`getzmqnotifications` names `pubsequence`. A node without the line
answers `[]`.

```console
$ bitcoin-cli -testnet4 getzmqnotifications
[
  {
    "type": "pubsequence",
    "address": "tcp://127.0.0.1:48330",
    "hwm": 1000
  }
]
```

## A reindex of the node

After a `-reindex`, the node's files may no longer hold the blocks and
undo data of the index at the places that it noted. A first build that
goes on sees it, and reads every block again. A complete index stops the
indexer: `Cannot open the index: The node's files do not hold the last
settled block at its place, …` when the reindex moved its last block, or
else `Cannot follow the chain: The node's files no longer hold the settled
block at height HEIGHT, … Build the index again.` Delete everything in
the folder of the index except a folder `node`, or give another folder with
`--dir`, and start the indexer: it builds the index again.

## What the indexer says of a node that is not ready

| Line | Cause |
|---|---|
| `No block files in BLOCKS: give the data folder of a PROGRAM node of NET with --node.` | `--node` is not the data folder or the `-blocksdir` of a node of that network; PROGRAM is `Bitcoin Core` or `Bitcoin Cash Node` |
| `The build stopped: The node's block files do not hold the first block of the network: the node is pruned, or the files are those of another network. The indexer needs every block, from the first.` | The node is pruned, or `--net` is not its network |
| `The node at URL is Bitcoin Cash Node VERSION, and --net NET is Bitcoin: …`, `The node at URL is Bitcoin Core VERSION, and --net NET is Bitcoin Cash: …` | `--node` and `--node-rpc` name a node of the other chain ([The version](#the-version)) |
| `The node's block files start with the magic bytes of NAMES, and --net is NET: …` | The first block file starts with the magic bytes of other networks: the files are those of another network, such as the testnet4 of the other chain. Each start checks it, before it builds or opens the index |
| `The node publishes no ZeroMQ sequence notifications, …` | No `zmqpubsequence` line for this network, or another program, such as another node, holds the port of its address |
| `The RPC of the node at URL cannot be reached: WHY. Until it answers, …` | The node is stopped, or its RPC is elsewhere: see `--node-rpc` |
| `The cookie file of the node, PATH, cannot be read: WHY. …` | The node is stopped, runs as another user, sets `rpcpassword`, or keeps its data folder elsewhere than `--node` |
| `The RPC of the node at URL refused the credentials of the indexer: …` | The user and the password of `--node-rpc` are wrong |
| `The node is Bitcoin Core VERSION, and the indexer is checked against Bitcoin Core 32.1 only. …` | Another release of Bitcoin Core: the indexer goes on |

[Messages](messages.md) lists every line.
