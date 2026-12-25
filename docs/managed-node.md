# The node that the indexer runs

Without `--node`, the indexer runs a node for itself: of Bitcoin Core on
the networks of Bitcoin, and of Bitcoin Cash Node on those of Bitcoin
Cash. You install nothing and write no `bitcoin.conf`. What follows is
the same for both programs, except where it names one.

## What a start does

1. **It asks, when the machine may have a node already.** The indexer
   does not start a second node without a word in two cases. In the
   first, a node of the network has its block files in `~/.bitcoin`, the
   default folder of both programs:

   ```console
   $ haskoin-indexer
   A node of btc has its files in /home/u/.bitcoin. The indexer uses a node that you run only when asked: --node /home/u/.bitcoin does that.
   Without it, the indexer runs a node of its own, with its files in /home/u/.haskoin-indexer/btc/node, which downloads the whole chain.
   Run a node of its own? [y/N]
   ```

   On mainnet and on regtest, the block files of Bitcoin and of Bitcoin
   Cash begin with the same bytes, and the indexer does not read them
   all to tell them apart. The question then names both networks, and
   `--node` takes the folder only if it is a node of the network:

   ```console
   $ haskoin-indexer --net bch
   A node of bch or of btc has its files in /home/u/.bitcoin: the files of these networks look the same. If it is a node of bch, the indexer uses it only when asked: --node /home/u/.bitcoin does that.
   Without it, the indexer runs a node of its own, with its files in /home/u/.haskoin-indexer/bch/node, which downloads the whole chain.
   Run a node of its own? [y/N]
   ```

   On testnet4 they differ, and the files of the other chain are no
   reason to ask. In the second case, the `PATH` has a `bitcoind` of the
   program of the network: you may run a node whose files are
   elsewhere, where the indexer cannot find them, such as a node
   installed from a package, or one with a `-datadir`:

   ```console
   $ haskoin-indexer
   This machine has Bitcoin Core: /usr/local/bin/bitcoind. If you run a node of btc with it, the indexer uses that node only when asked: --node DIR does that, with the data folder of the node.
   Without it, the indexer runs a node of its own, with its files in /home/u/.haskoin-indexer/btc/node, which downloads the whole chain.
   Run a node of its own? [y/N]
   ```

   A `bitcoind` of the other chain on the `PATH` is no reason to ask.

   `y` or `yes` goes on. Any other answer starts nothing, and ends the
   program with `Nothing was started. To use your node, start the indexer
   with --node /home/u/.bitcoin.`, or `with --node DIR, the data folder of
   the node.` The indexer asks once: not when `--node-data` or
   `--bitcoind` say that you want its node, and not once the folder of
   its node is there. A program with no terminal, such as a service,
   cannot ask: it ends with a line that names the two options, `--node`
   and `--node-data`. The rule is the same on every network: on regtest
   the question says `on a new chain` in the place of `which downloads
   the whole chain`.
2. **It checks the room on the drive**, before the first start of its
   node: [Room on the drive](#room-on-the-drive).
3. **It finds `bitcoind`**: the program of `--bitcoind PATH`, or the
   `bitcoind` of the `PATH`, or the one that it downloaded before. It
   runs `bitcoind --version` on each, in a temporary data folder of
   `~/.haskoin-indexer` that it deletes after, to learn which program it is. It never runs the
   program of the other chain: a `bitcoind` of Bitcoin Core on a network
   of Bitcoin Cash, or the reverse. When `--bitcoind` names one, the
   indexer ends ([Messages](messages.md)). When the `PATH` has one, the indexer says
   that it does not run it, and looks further:

   ```console
   $ haskoin-indexer --net bchtest4
   The bitcoind of the PATH, /usr/local/bin/bitcoind, is Bitcoin Core 32.1.0, and --net bchtest4 is Bitcoin Cash: the indexer does not run it.
   ```

   When it finds no `bitcoind` of the program of the network, it asks
   `Download it? [Y/n]`, and downloads it after a yes ([The Bitcoin Core
   that the indexer downloads](node-downloads.md#the-bitcoin-core-that-the-indexer-downloads), [The Bitcoin Cash Node that the indexer
   downloads](node-downloads.md#the-bitcoin-cash-node-that-the-indexer-downloads)). It then names the program that it runs, as in `The node
   of the indexer is Bitcoin Core 32.1.0, the bitcoind of the PATH:
   /usr/local/bin/bitcoind.` A `bitcoind` that names neither program,
   such as a build of another project, runs, with a line that says what
   its `--version` says. A release other than the one that the indexer
   is checked against gets the warning of [The version](own-node.md#the-version) when the node
   starts.
4. **It takes the port of its server**, which listens only once the
   indexer serves: a port where a server listens ends the start with
   `Cannot serve on 127.0.0.1:3000: Address already in use.`, before the
   node starts.
5. **It starts the node**, and waits until its RPC answers.
6. **It waits for the chain**, when it has no index yet: the node
   downloads and checks every block, for hours on mainnet, and days on a
   slow machine or line. The indexer prints a line for each hundredth of
   the chain. A stop keeps what the node has, and the next start goes on
   from there. With an index, the indexer serves at once, while the node
   catches up with the blocks that it missed.
7. **It builds the index, and serves**, as with a node that you run:
   [Run](running.md).

A first start on testnet4, from nothing, with a program that the option
names, so that the indexer asks nothing:

```console
$ haskoin-indexer --net btctest4 --bitcoind /usr/local/bin/bitcoind
The node of the indexer is Bitcoin Core 32.1.0, the bitcoind of --bitcoind: /usr/local/bin/bitcoind.
Starting the node of the indexer, with its files in /home/u/.haskoin-indexer/btctest4/node.
The node is confined: it may write only in its folder, read only there and in the folders of the system, and open no Unix socket (Landlock ABI 8).
The node downloads and checks the chain before the indexer builds its index: hours on mainnet, and days on a slow machine or line. A stop keeps what the node has.
The node has checked 0% of the chain, up to block 0 of 3801.
The node has checked 1% of the chain, up to block 27650 of 164707.
…
The node has checked 99% of the chain, up to block 163516 of 164707.
The node has the chain: blocks 0 to 164707.
Building the index in /home/u/.haskoin-indexer/btctest4 from the block files in /home/u/.haskoin-indexer/btctest4/node/testnet4/blocks.
```

The hundredths are those of the node's own measure, which counts
transactions and not blocks: the first blocks are almost empty.

## Its files

The node keeps its files in the folder `node` of the index:
`~/.haskoin-indexer/NAME/node`, or `DIR/node` with `--dir DIR`.
`--node-data DIR` gives another folder, such as one on a larger drive.
A folder that holds the blocks of a node of another network, and none
of the network of `--net`, is refused: the node would read the
`bitcoin.conf` of the other node, and the indexer notes one node only
in a folder. The folder is a data folder of Bitcoin Core or of Bitcoin
Cash Node, with three files of the indexer:

| File | What it holds |
|---|---|
| `indexer-node` | The process of the node and its two ports ([The file indexer-node](#the-file-indexer-node)) |
| `indexer-bitcoind.err` | What the node wrote on its standard error at its last start: why it did not start |
| `indexer-lock` | Nothing: the indexer that runs the node holds a lock on it, so that a second indexer does not take the node ([One indexer on a folder](running.md#one-indexer-on-a-folder)) |
| `debug.log`, or `testnet4/debug.log`, `regtest/debug.log` | The log of the node |

### The file indexer-node

The indexer writes `indexer-node` as soon as the node runs, before the
node answers its RPC, and writes it again at each start of the node. A
program that reads it, such as a test that mines on the node of the
indexer, can rely on this format:

- Each line is a name, one space and a value, and ends with a newline.
- The first three lines, in this order: `pid` and the number of the
  process of the node, `rpc` and the port of its RPC on `127.0.0.1`, and
  `sequence` and the port of its notifications on `127.0.0.1`. The name
  `sequence` is the same on Bitcoin Cash Node, whose notifications are
  others.
- In wallet mode, two more lines: `mode wallet`, and `index` with the id
  of the index ([What the folder of a wallet index holds](wallet-mode.md#what-the-folder-of-a-wallet-index-holds)).
  A whole index writes the first three lines only.

```text
pid 4242
rpc 40797
sequence 47611
mode wallet
index 1f2e3d4c5b6a79881f2e3d4c5b6a7988
```

The file is replaced whole, never written in place: a reader finds the
old file or the new one. It stays after the node stops, so its `pid`
may name a process that has ended. The RPC takes the cookie of the node,
`.cookie` in the folder of the network (`regtest/.cookie`,
`testnet4/.cookie`), or in the folder itself on mainnet. For example,
the port of the RPC of the node of an index in `index`:

```console
$ awk '/^rpc /{print $2}' index/node/indexer-node
40797
```

## Its settings

The indexer gives the node its settings as arguments, and writes no
`bitcoin.conf`:

| Argument | Why |
|---|---|
| `-datadir=DIR`, `-blocksdir=DIR` | The files of the node in its folder, the blocks too |
| `-chain=main`, `testnet4` or `regtest` | Bitcoin Core: the network of `--net` |
| `-regtest=0`, `-testnet=0`, `-testnet4=0`, `-scalenet=0`, `-chipnet=0`, with `=1` for the network of `--net` | Bitcoin Cash Node, which has no `-chain`: the network of `--net`. All five, so that a `bitcoin.conf` cannot add another |
| `-nowallet` | Bitcoin Cash Node, which otherwise makes a wallet that the indexer does not use |
| `-prune=0` | Every block: the index reads them in the node's files |
| `-server=1`, `-rpcbind=127.0.0.1`, `-rpcallowip=127.0.0.1`, `-rpcport=PORT` | The RPC, for this machine only, on a free port |
| `-rpcpassword=`, `-rpccookiefile=.cookie` | The cookie file of the RPC, in its usual place |
| `-zmqpubsequence=tcp://127.0.0.1:PORT` | Bitcoin Core: the notifications, for this machine only, on a free port |
| `-zmqpubhashtx=tcp://127.0.0.1:PORT`, `-zmqpubhashblock=tcp://127.0.0.1:PORT` | Bitcoin Cash Node, which has no `sequence`: the notifications, on one free port |
| `-listen=0` | No connection from other nodes. The node connects to other nodes itself |
| `-daemon=0`, `-printtoconsole=0` | The node is a child of the indexer, and logs to `debug.log` |

The two ports are not those of the program, so that the node runs
beside another node of the machine. The indexer takes two free ports at
the first start, and the same ones at each later start while they are
free.

Your own settings go in a `bitcoin.conf` of the folder of the node, which
you create: `dbcache=4000` for a faster first download on a machine with
memory, a proxy on a port, a limit of the traffic ([What the node may
reach](#what-the-node-may-reach) says what the node may not reach). On testnet4 and regtest they go
under `[testnet4]` and `[regtest]` for Bitcoin Core, and under `[test4]`
and `[regtest]` for Bitcoin Cash Node. An argument wins over the same
setting of the file, so the file cannot undo what the table sets.

To ask the node something, give `bitcoin-cli` of the same program its
folder and its port, which is in `indexer-node`, with `-testnet4` or
`-regtest` for those networks:

```console
$ bitcoin-cli -regtest -datadir=index/node -rpcport=40797 getblockcount
0
```

## What the node may reach

The node talks to strangers on the network all day. A flaw of the node
that one of them finds could let it run its own code in the node, as
your user, with every file of your user. So the indexer starts its node
confined, in both modes and at each start, with two features of Linux
that need no privilege:

- **Landlock** lets the node write only in its folder, where its blocks
  are too. It may read only there, in `/etc`, and in the folders of the
  system: `/usr`, `/lib`, `/lib64` and the like, `/bin` and `/sbin`, and
  the stores of Nix and Guix. It may run its program, and read its
  libraries, wherever they are. On Linux 6.12 or later, it also may not
  send a signal to another program of yours.
- **A filter of system calls** refuses the node every Unix socket.
  Through such a socket, such as the bus of your desktop session, a
  program can ask your session to start any command, outside the
  confinement.

The network is not confined: the node connects to its peers, and the
indexer reaches its RPC and its notifications. Nor are its memory and
its use of the processors.

The line after the start of the node says how it is confined:

```console
Starting the node of the indexer, with its files in /home/u/.haskoin-indexer/btc/node.
The node is confined: it may write only in its folder, read only there and in the folders of the system, and open no Unix socket (Landlock ABI 8).
```

What the system needs:

- **Landlock**, in Linux 5.13 or later, turned on at boot, as the common
  distributions do. Without it, the node starts as before, unconfined,
  and the indexer warns on its standard error. In a container whose
  filter refuses the calls of Landlock, for instance:
  `The node is not confined: this system does not give Landlock
  (Operation not permitted), and the node may read and write every file
  of this user.`
- **x86-64, 64-bit ARM or 64-bit RISC-V**, for the filter of Unix
  sockets. On another processor, Landlock alone confines the node, and
  the line says that the Unix sockets stay open.

When the system has Landlock but refuses a later step, the node does not
start: a confinement that falls away on an error would be none. The
indexer then ends with the step and the reason, as in `The indexer
cannot run PATH: it cannot be confined: landlock_restrict_self failed
(WHY). To run a node yourself instead, give its folder with --node.`

What this means for the settings of the node:

- A setting in its `bitcoin.conf` that names a file outside the folder
  of the node fails, as the node may not open that file: `debuglogfile`,
  `walletdir`, `loadblock` and the like. A link in the folder to a file
  outside does not help.
- A command of `blocknotify` or `alertnotify` runs confined too: it may
  run the programs of the system, and write in the folder of the node
  only.
- A setting of a Unix socket fails, such as a proxy on one
  (`proxy=unix:/run/tor/socks`): give a port on the loopback instead.
- A `--bitcoind` that is a script may start the programs of the system
  only. A script that starts a `bitcoind` of your own folders ends with
  `Permission denied`: give that `bitcoind` itself to `--bitcoind`.

The indexer does not confine a node that you run and give with
`--node`: you start that node yourself.

## Its stop, and what happens when it ends

The indexer stops its node when it stops, on Ctrl-C or SIGTERM. It asks
the node to stop and waits until the node has written its data to the
drive, which can take minutes:

```console
^CStopping.
Stopping the node, which writes its data to the drive first: this can take minutes.
The node has stopped.
Stopped.
```

The indexer never kills its node: a node that is killed can damage its
files, and download the chain again. A second Ctrl-C does not hurry the
stop.

- **The indexer is killed, or crashes.** Its node goes on. The next start
  finds it, by `indexer-node`, and uses it: `The node of the indexer runs
  already, with its files in DIR: the indexer uses it.` To stop such a
  node without the indexer: `bitcoin-cli -datadir=DIR -rpcport=PORT stop`.
- **The node ends by itself**, as on a full drive. The indexer says so on
  its standard error, with the last line that the node wrote, and starts
  it again 5 seconds later, on the same ports. A node that ends within a
  minute of its start waits twice as long each time, up to a minute.
  Meanwhile the indexer answers from the blocks that it has.
- **The node ends as it starts, at the start of the indexer**, as when
  another program holds its folder. The indexer ends with the last line
  that the node wrote.

## Room on the drive

Before the first start of its node, the indexer compares the free room
with what the network took when it was measured:

| Network | The node | The first build of the index, at its peak | Measured |
|---|---|---|---|
| `btc` | 910 GB | 265 GB | December 2026, heights 978,160 and 980,205 |
| `btctest4` | 15 GB | 3 GB | December 2026, heights 164,707 and 167,856 |
| `btcreg` | nothing | nothing | |
| `bch` | 254 GB | 76 GB | December 2026, heights 980,580 and 981,658 |
| `bchtest4` | 1 GB | 1 GB | December 2026, height 335,523 |
| `bchreg` | nothing | nothing | |

The figures are rounded up to whole gigabytes. The chain only grows: a
drive with less cannot hold it, and the indexer ends with the numbers,
such as `The drive of /home/u/.haskoin-indexer/btc/node has 719 GB free.
The node of btc needs 910 GB there or more, and the first build of the
index 265 GB: 1175 GB in all. Free some room, or give folders on other
drives with --node-data and --dir.` A drive with a little more may still
fill up later. When the node and the index are on two drives, each drive
is compared with its part. After the build, the index of
mainnet keeps 152 GB: see `--dir`.
