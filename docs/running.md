# Run

The program `haskoin-indexer` has one command. With no option, it runs a
node of mainnet of Bitcoin for itself, and the first start waits until that node has
downloaded the chain: [The node that the indexer runs](managed-node.md). The first start
then builds the
index from the files of the node. For mainnet this took about 8
minutes on a machine of 24 cores with a drive of flash, and 12 minutes
inside 4 cores and 8 GB of the same machine. A drive of flash that
receives no TRIM, such as one under disk encryption without discards,
gets slower from one build to the next.
The index holds the blocks up to 100 below
the best block of the node. The program then opens the index, and reads
the blocks of the node's files above it into memory: on mainnet, 8 to 30
seconds, and up to 40 when it writes blocks into its files at the same
time. It keeps what it read in the folder `follower` of the index, 64 to
154 MB on mainnet, and keeps it up to date: a later start reads only
what the node wrote since, and takes 0.8 to 1.8 seconds on mainnet. Then
the program answers requests, and reads the node's whole
mempool: on mainnet, 32,000 transactions in 2 seconds. It follows the node
until it gets SIGINT (Ctrl-C) or SIGTERM. When the node cannot be reached,
the program says so, looks at the node's files every 5 seconds for new
blocks meanwhile, and connects again by itself.

On Bitcoin Cash, its node is one of Bitcoin Cash Node: [Bitcoin Cash](bitcoin-cash.md)
gives an example.

A first start on regtest, where the indexer runs its node, on a machine
with a `bitcoind` on its `PATH`. The indexer asks first, and the answer
here is `y`:

```console
$ haskoin-indexer --net btcreg --dir index
This machine has Bitcoin Core: /usr/local/bin/bitcoind. If you run a node of btcreg with it, the indexer uses that node only when asked: --node DIR does that, with the data folder of the node.
Without it, the indexer runs a node of its own, with its files in /home/u/index/node, on a new chain.
Run a node of its own? [y/N] y
The node of the indexer is Bitcoin Core 32.1.0, the bitcoind of the PATH: /usr/local/bin/bitcoind.
Starting the node of the indexer, with its files in /home/u/index/node.
The node is confined: it may write only in its folder, read only there and in the folders of the system, and open no Unix socket (Landlock ABI 8).
Building the index in index from the block files in /home/u/index/node/regtest/blocks.
This takes a while. If the program stops, the next start goes on from the last step done.
Read the list of the node's blocks in 0.0 s: the index takes blocks 0 to 0.
The build may use 24 cores and 25.1 GiB of memory.
Step 1 of 4: reading the blocks.
Step 1 of 4 done in 0.0 s.
Step 2 of 4: finding the input that spends each output.
Step 2 of 4 done in 0.0 s.
Step 3 of 4: sorting the ids of the transactions.
Step 3 of 4 done in 0.0 s.
Step 4 of 4: sorting the addresses.
Step 4 of 4 done in 0.0 s.
The index is complete: blocks 0 to 0, in 0.1 s.
Opening the index and reading the node's newer blocks.
Serving blocks 0 to 0 on 127.0.0.1:3000 with 4 cores.
It follows the node through its RPC at http://127.0.0.1:40797 and its ZeroMQ notifications.
The indexer hears the node at tcp://127.0.0.1:47611, and reads its whole mempool.
The indexer has the node's mempool: 0 transactions.
```

A new regtest chain has one block. The indexer follows the blocks that
you mine on its node, with the port of the line above:

```console
$ bitcoin-cli -regtest -datadir=index/node -rpcport=40797 createwallet w
$ bitcoin-cli -regtest -datadir=index/node -rpcport=40797 -generate 101
```

Both print JSON, which is left out here. The indexer then writes `Block
101 joined the chain.` on its standard error.

A first start on a regtest node that you run, whose data folder is `node`,
with the line `zmqpubsequence=tcp://127.0.0.1:28332` in its
`bitcoin.conf`:

```console
$ haskoin-indexer --net btcreg --node node --dir index
Building the index in index from the block files in node/regtest/blocks.
This takes a while. If the program stops, the next start goes on from the last step done.
Read the list of the node's blocks in 0.0 s: the index takes blocks 0 to 140.
The build may use 24 cores and 24.9 GiB of memory.
Step 1 of 4: reading the blocks.
Step 1 of 4 done in 0.5 s.
Step 2 of 4: finding the input that spends each output.
Step 2 of 4 done in 0.1 s.
Step 3 of 4: sorting the ids of the transactions.
Step 3 of 4 done in 0.1 s.
Step 4 of 4: sorting the addresses.
Step 4 of 4 done in 0.1 s.
The index is complete: blocks 0 to 140, in 0.8 s.
Opening the index and reading the node's newer blocks.
Serving blocks 0 to 240 on 127.0.0.1:3000 with 4 cores.
It follows the node through its RPC at http://127.0.0.1:18443 and its ZeroMQ notifications.
The indexer hears the node at tcp://127.0.0.1:28332, and reads its whole mempool.
The indexer has the node's mempool: 0 transactions.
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

When the indexer runs the node, it stops the node too, between these two
lines: [Its stop, and what happens when it ends](managed-node.md#its-stop-and-what-happens-when-it-ends).

A stop during the first build keeps what the build did. The next start goes
on from the last step that the build completed. A stop while the indexer
writes blocks into its files, which it does about once a day, leaves
files that the next start repairs.

While it serves, the indexer writes on its standard error a line for each
change of the chain, such as `Block 241 joined the chain.`: [Messages](messages.md)
lists the lines. A line that nothing reads is lost, and the indexer goes
on: when the reader of its output or of its log has ended, as `| tee`
that a Ctrl-C stopped, or does not read, it still follows the node,
answers, and stops without an error.

On mainnet, the questions that haskoin-wallet asks at a sync of a wallet
of 5,000 addresses took about a second in all, inside 4 cores and 8 GB:
[Through HTTP](design/http.md) of the design gives each measure. One full
transaction took 0.06 to 0.07 ms when the system had its files in
memory, and 1.5 to 1.7 ms when it read them from the drive.

## Who can reach the server

The server listens on `127.0.0.1` by default, so only the programs of
this machine reach it; `--host` changes that ([Options](options.md)). The
server does not limit how many finished answers wait for slow clients. A
large answer takes much memory while it waits: a page of 200,000 unspent
outputs takes about 57 MiB. So put a server that clients you do not
trust can reach behind a reverse proxy that buffers the answers and
limits the connections.

## One indexer on a folder

A start locks the folder of its index, so that a second indexer of this
machine cannot use it at the same time. A second start on the folder is
refused, and changes nothing there:

```console
$ haskoin-indexer --net btcreg --node node --dir index
Another indexer runs on this folder.
```

The indexer also locks the data folder of the node that it runs, so that
two indexers never share one node, and a `--temp` folder that is not the
folder of the index, for the time of the first build: two builds in one
folder delete each other's files. It does not lock the folder of a node
that you run, in which it writes nothing, but for a node with `prune=1`
that a wallet index claims: the index locks that folder itself, with no
lock file in it ([The node of wallet mode](wallet-mode.md#the-node-of-wallet-mode)).

Each folder has two lock files, and a start takes both: the file `lock`
in the folder, or `indexer-lock` in the folder of a node, and a file of
`~/.haskoin-indexer/locks`. The name of the second comes from the device
and the number of the folder on its filesystem, so that every path to
the folder gives the same lock, and the file holds the path of the
folder. When the filesystem of the folder cannot lock, such as a network
filesystem whose lock service does not answer, the start takes the
second file only, and says so on its standard error. When it can take
neither, it does not start.

The system releases the locks when the program ends, however it ends:
after a `kill -9`, the next start takes them, and the node that still
runs ([Its stop, and what happens when it ends](managed-node.md#its-stop-and-what-happens-when-it-ends)). The node holds no
lock. The program never deletes the lock file of a folder: a `--temp`
folder keeps its file `lock` after the build, and so stays. Only a
program that embeds the indexer deletes one, as the last file of a
wallet index that it deletes ([Deleting an index](library.md#deleting-an-index)). In
`~/.haskoin-indexer/locks`, each start deletes the files of the folders
that are gone, and of folders deleted and made again, which have new
files: only files that no indexer holds. A start makes the folder of
the index and its file `lock` before anything else, also when it then
stops for another reason.

The locks keep off a second indexer of this machine only. A folder of a
network filesystem that two machines use is not protected: give each
machine a folder of its own.
