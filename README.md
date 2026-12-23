# haskoin-indexer

[![CI](https://github.com/tzwierzbicki/haskoin-indexer/actions/workflows/ci.yml/badge.svg)](https://github.com/tzwierzbicki/haskoin-indexer/actions/workflows/ci.yml)
[![Hackage haskoin-indexer](https://img.shields.io/hackage/v/haskoin-indexer.svg?label=haskoin-indexer)](https://hackage.haskell.org/package/haskoin-indexer)
[![Hackage haskoin-core](https://img.shields.io/hackage/v/haskoin-core.svg?label=haskoin-core)](https://hackage.haskell.org/package/haskoin-core)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](https://github.com/tzwierzbicki/haskoin-indexer/blob/master/LICENSE)

An indexer of the chains of Bitcoin and Bitcoin Cash for
[haskoin-wallet](https://github.com/jprupp/haskoin-wallet). It answers the
questions the wallet asks its server, with the routes and the JSON of
[Haskoin Store](https://github.com/jprupp/haskoin-store), and it has no
database.

The indexer keeps no copy of the chain. It reads the block and undo files of
a node of Bitcoin Core 32.1 on the same machine, and keeps flat arrays and
sorted files that say where things are, written with the library
[sediment](https://github.com/jprupp/sediment). On Bitcoin Cash, it reads the files
of a node of Bitcoin Cash Node 29.2.0. The formats of these files are
internal to the node, and another release may change them: the indexer is
checked against these two releases only, and warns of any other node.

By default the indexer runs its node itself. When the machine has no
`bitcoind`, the indexer asks, then downloads the node and checks its
SHA-256. With `--node DIR`, the indexer uses a node that you run instead.

In wallet mode, the indexer indexes the accounts of one wallet only, and
its node deletes each block once the indexer has read it.

## Requirements

- Linux. With Landlock, in Linux 5.13 or later, the indexer confines the
  node that it runs.
- Room on the drive. For mainnet of Bitcoin in December 2026: 910 GB for
  the node, and 152 GB for the index, with 338 GB at the peak of its first
  build. For mainnet of Bitcoin Cash: 254 GB for the node, and 41 GB for
  the index, with 113 GB at the peak. Testnet4 of Bitcoin takes 15 GB for
  the node, and 1.6 GB for the index:
  [Room on the drive](https://github.com/tzwierzbicki/haskoin-indexer/blob/master/docs/managed-node.md#room-on-the-drive).
- Memory. 8 GB is enough for the indexer, with the whole index of
  mainnet: the first build of Bitcoin took 12 minutes inside 4 cores and
  8 GB. By default the
  first build uses half of the memory available (`--build-memory`). Once
  it serves mainnet of Bitcoin, the indexer holds 1 to 2.5 GB, and about
  3 GB while it joins its files, about every 3 months. Wallet mode holds
  less than 1 GB. The node takes memory of its own besides.
- The C library `libsecp256k1`, 0.4.0 or later, and [Stack] to build the
  program: [Install](#install).
- No node to install or to set up, by default. To use a node that you run,
  see [Configure a node that you run](https://github.com/tzwierzbicki/haskoin-indexer/blob/master/docs/own-node.md).

## Install

The indexer is built from its source, with [Stack]. These commands are for
Debian and Ubuntu. [Install](https://github.com/tzwierzbicki/haskoin-indexer/blob/master/docs/install.md) says what each package is
for, how to build the secp256k1 library on a system whose own is too old,
and the other ways to get Stack.

1. Install what the build needs:

   ```console
   sudo apt install git g++ gcc libc6-dev libffi-dev libgmp-dev make xz-utils \
     gnupg netbase zlib1g-dev pkg-config libsecp256k1-dev
   ```

   The secp256k1 library must be 0.4.0 or later:
   `pkg-config --modversion libsecp256k1` prints its version. Ubuntu 24.04
   ships 0.2.0, which is too old; Ubuntu 26.04 ships one that does.

2. Install Stack with [GHCup], the main installer of the Haskell tools. Run
   the second command as yourself, without `sudo`, and keep the answer that
   its installer proposes for each question. Then open a new terminal.

   ```console
   sudo apt install build-essential curl libncurses-dev
   curl --proto '=https' --tlsv1.2 -sSf https://get-ghcup.haskell.org | sh
   ```

3. Build the indexer, and install it in `~/.local/bin`. The first build
   compiles every package that the indexer uses, so it takes much longer
   than the next ones.

   ```console
   git clone https://github.com/tzwierzbicki/haskoin-indexer.git
   cd haskoin-indexer
   stack build
   stack install
   ```

4. Open a new terminal, and ask the indexer for its version:

   ```console
   $ haskoin-indexer --version
   haskoin-indexer 0.1.0
   ```

   A shell that does not find `haskoin-indexer` has no `~/.local/bin` on
   its `PATH`. On Debian and Ubuntu, log out and log in again. If the
   indexer is still not found, add the directory, then open a new
   terminal. In bash:

   ```console
   echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.bashrc
   ```

   [Put `haskoin-indexer` on your `PATH`](https://github.com/tzwierzbicki/haskoin-indexer/blob/master/docs/install.md#put-haskoin-indexer-on-your-path)
   has the line for zsh and for fish.

## Get started

Start the indexer on testnet4 of Bitcoin:

```console
$ haskoin-indexer --net btctest4
```

The indexer runs a node of its own. It asks first when the machine already
has a node of that network, and before it downloads Bitcoin Core. The first start waits until the node has downloaded the
chain, then builds the index from the node's files. On mainnet, the build
took about 8 minutes on a machine of 24 cores with a drive of flash. The
indexer then answers on `127.0.0.1:3000`, the port of haskoin-store, and
follows the node's blocks and mempool. Its index is in
`~/.haskoin-indexer/btctest4`.

Once it answers, ask it a question from another terminal:

```console
$ curl 'http://127.0.0.1:3000/health'
```

Point haskoin-wallet at `http://127.0.0.1:3000` as at a server of
haskoin-store. Ctrl-C stops the indexer, and its node too. The next start
goes on from where it stopped.

With no option, the indexer runs on mainnet of Bitcoin. `--net bch` gives
mainnet of Bitcoin Cash, and `--help` lists the options.

## Performance

These figures were measured on mainnet in December 2026, with the
release build, on a machine with a drive of flash. A slower drive or
fewer cores make the first build longer.
[The first build](https://github.com/tzwierzbicki/haskoin-indexer/blob/master/docs/design/first-build.md) of the design gives each
measure and how it was taken.

**The first build.** It starts once the node has the chain.

| Index | Time | Machine |
|---|---|---|
| Whole index, Bitcoin | about 8 minutes | 24 cores |
| Whole index, Bitcoin | about 12 minutes | 4 cores and 8 GB |
| Whole index, Bitcoin Cash | a little over 2 minutes | 24 cores |
| Wallet mode, Bitcoin, 3 accounts, from a node that has the chain | 23 minutes, on about 2 cores | 24 cores |

With a node that the indexer runs, the first start waits for the node's
download of the chain, which takes much longer. In wallet mode, the
index reads each block while the node downloads it.

**A start.** The first start of the server reads the node's newest blocks
in 8 to 30 seconds. A later start takes 0.8 to 1.8 seconds. The indexer
then reads the node's whole mempool: 32,000 transactions in 2 seconds.

**The answers.** The time of each request, through HTTP, from the start of
the request to the end of its answer. The server ran inside 4 cores and
8 GB, with its files in the cache of the system:

| Route | Request | Time |
|---|---|---|
| `GET /block/best` | | 0.5 ms |
| `GET /block/latest` | 100 blocks | 2 ms |
| `GET /block/heights` | 100 blocks | 1.3 ms |
| `GET /transactions/block/HASH` | A block of 4,400 to 7,700 transactions | 80 to 110 ms |
| `GET /transactions/raw` | 100 transactions | 3.3 ms |
| `GET /transactions` | One transaction, in full | 0.6 ms |
| `GET /transactions` | 100 transactions, in full | 17 ms |
| `GET /address/balances` | 5,000 addresses, 100 a request | 55 ms in all |
| `GET /address/unspent` | 5,000 addresses, 100 a request | 47 ms in all |
| `GET /address/ADDRESS/transactions` | The newest 100 transactions | 1 to 4 ms |
| `GET /address/ADDRESS/transactions` | 200,000 transactions | 1.1 s |
| `GET /address/unspent` | 200,000 outputs of one address | 1.6 to 2 s |

The questions that haskoin-wallet asks at a sync of a wallet of 5,000
addresses take about a second in all. When the system must read the
files from the drive, a small request takes 1 to 2 ms more. With 4
clients, the server gave 113,000 answers of `/health` a second, and
55,000 lists of the newest 100 transactions of an address, on testnet4.
A client that asks for gzip got 60,000 and 33,000.

## Documentation

- [Install](https://github.com/tzwierzbicki/haskoin-indexer/blob/master/docs/install.md): what the build needs, the ways to get
  Stack, the tests, and what the indexer uses when it runs.
- [Run](https://github.com/tzwierzbicki/haskoin-indexer/blob/master/docs/running.md): what a start does, step by step, with an example
  on regtest, and the locks of a folder.
- [The node that the indexer runs](https://github.com/tzwierzbicki/haskoin-indexer/blob/master/docs/managed-node.md): its start, its
  files, its settings, its confinement, its stop, and the room it takes.
- [The nodes that the indexer downloads](https://github.com/tzwierzbicki/haskoin-indexer/blob/master/docs/node-downloads.md): how to
  check the archives of Bitcoin Core and Bitcoin Cash Node yourself.
- [Configure a node that you run](https://github.com/tzwierzbicki/haskoin-indexer/blob/master/docs/own-node.md): its version, its
  `bitcoin.conf` for one network or two, its RPC, and its checks.
- [Bitcoin Cash](https://github.com/tzwierzbicki/haskoin-indexer/blob/master/docs/bitcoin-cash.md): its node, its mempool, tokens, and
  the one-minute blocks of May 2027.
- [Wallet mode](https://github.com/tzwierzbicki/haskoin-indexer/blob/master/docs/wallet-mode.md): an index of the accounts of one
  wallet, on a node that keeps few blocks.
- [Options](https://github.com/tzwierzbicki/haskoin-indexer/blob/master/docs/options.md): each option of the program, and its default.
- [Routes](https://github.com/tzwierzbicki/haskoin-indexer/blob/master/docs/routes.md): the routes that the indexer answers, the report
  of `/health`, and the limits of a request.
- [Messages](https://github.com/tzwierzbicki/haskoin-indexer/blob/master/docs/messages.md): each line that the program prints, and
  what it means.
- [Using the indexer as a library](https://github.com/tzwierzbicki/haskoin-indexer/blob/master/docs/library.md): the interface of a
  program that runs a wallet index of its own, as hw does.
- [The design](https://github.com/tzwierzbicki/haskoin-indexer/blob/master/docs/design/README.md): how the indexer is made and why,
  for contributors.
- [CHANGELOG.md](https://github.com/tzwierzbicki/haskoin-indexer/blob/master/CHANGELOG.md): the changes of each version.

[Stack]: https://docs.haskellstack.org
[GHCup]: https://www.haskell.org/ghcup/
