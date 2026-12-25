# Wallet mode

Wallet mode indexes the accounts of one wallet only, where the whole
index answers for every address of the chain. It keeps the whole history
of each account, and needs neither the room of the whole index nor a
node that keeps every block: the node that the indexer runs deletes each
block once the indexer has read it. haskoin-wallet syncs and publishes
with it as with the whole index, for the addresses of its accounts.

The mode is chosen at the first start of an index, with `--wallet`, and
kept in the folder of the index: a later start needs no option of wallet
mode. A folder holds one mode. To index another wallet, or to go back to
the whole index, give another folder with `--dir`.

## A first start in wallet mode

`--descriptors FILE` gives the accounts: a file of output descriptors,
one a line, or the file that `hw exportwallet` writes. Each account is
`pkh(KEY)`, `wpkh(KEY)` or `sh(wpkh(KEY))`, where KEY is an extended
public key with its origin and both its chains, `/<0;1>/*`, or with one
line for `/0/*` and one for `/1/*`. A line that starts with `#` is a
comment. The keys give every address of the wallet, and so its whole
history: the file must be readable by its owner only (`chmod 600`), and
`--descriptors -` reads it on the standard input instead. A key never
goes on the command line, where the history of the shell and `ps` show
it.

A first start on regtest, where the indexer runs its node, on a machine
with a `bitcoind` on its `PATH`. The indexer asks two questions, and the
answers here are `y`:

```console
$ cat accounts.txt
wpkh([0d434833/84h/1h/0h]tpubDD7F3M2NNQsKm86zYcfCD8QeTCkYdn92knMsh6AVmro1qkSxbUwrK2QU3p2yysteUPBvFFfxZQQ3zZ8QgkxNC5pntKHL88RW9T8PdVbz53E/<0;1>/*)
$ chmod 600 accounts.txt
$ haskoin-indexer --net btcreg --dir index --wallet --descriptors accounts.txt
Wallet mode follows only this account, and keeps the whole history of it:
  wpkh [0d434833/84h/1h/0h]
The node deletes each block once the indexer has read it.
An account with transactions that you add after this first sync needs the whole chain downloaded again: less than 1 MB, and as long as this first sync. An account never used can be added at any time.
Start the first sync with this account? [y/N] y
This machine has Bitcoin Core: /usr/local/bin/bitcoind. If you run a node of btcreg with it, the indexer uses that node only when asked: --node DIR does that, with the data folder of the node.
Without it, the indexer runs a node of its own, with its files in /home/u/index/node, on a new chain.
Run a node of its own? [y/N] y
The node of the indexer is Bitcoin Core 32.1.0, the bitcoind of the PATH: /usr/local/bin/bitcoind.
Starting the node of the indexer, with its files in /home/u/index/node.
The node is confined: it may write only in its folder, read only there and in the folders of the system, and open no Unix socket (Landlock ABI 8).
Opening the wallet index of 1 account in index.
Serving the wallet index on 127.0.0.1:3000 with 4 cores.
It follows the node through its RPC at http://127.0.0.1:42489, its REST interface and its ZeroMQ notifications.
The indexer hears the node at tcp://127.0.0.1:37709, and reads its whole mempool.
The indexer has the node's mempool: 0 transactions.
The wallet index has the node's chain, up to block 0, and follows the node.
```

The first question lists the accounts by their type and their origin. A
yes starts the first sync: the indexer reads each block of the node's
chain once, through the node's REST interface, and keeps what pays or
spends an address of the accounts. A no, or no answer, starts nothing
and writes nothing in the folder of the index, which can still take
either mode. `--yes` answers yes in advance, for a program with no
terminal: without it, such a program stops after the question, with a
line that names the option. `--yes` does not answer the question of a
node folder that holds the blocks of another ([The node of wallet
mode](#the-node-of-wallet-mode)). While the first sync runs, the indexer
writes how far it is every 30 seconds, and `/health` says it too, and
is not healthy (503) until the sync has ended. On
mainnet the node of the indexer has no block at a first start: it
downloads the chain, and the index reads each block as it comes. The
indexer says so (`The node downloads the chain: …`), then how far the
index has read every 30 seconds, and that the index has the node's
chain once the download is over. With `--node`, on a node of Bitcoin
mainnet that keeps its blocks, the first sync of three accounts read
980,000 blocks in 13 minutes, and the program held 470 MB of memory on
average and 1,050 MB at most (on 2026-12-25, on a machine of 24 cores;
the index uses about three of them for this work). With the node that the indexer runs, which
downloaded the chain from a node on the same machine, the first sync
took 3 hours 17 minutes, and the program held 895 MB at most (on
2026-12-15). On regtest, a node of a new chain has
no chain to download, and the index has its chain at once, as above.
haskoin-wallet does not sync with the indexer meanwhile: `hw sync` says
`The store at URL says it is not healthy: it is building its database`,
or `…: its node is still downloading the chain` while the index waits
for the node's download. Any question about addresses and transactions
is refused until the sync has ended ([What wallet mode answers](#what-wallet-mode-answers)). At a
later start, the indexer reads the blocks that came while it was
stopped, and `hw sync` says `…: it is checking its chain against its
node, as after each start, …`. Then the indexer reads the node's
mempool, and `hw sync` says that the store `is still loading its
unconfirmed transactions` for that moment.

A new regtest chain has one block. A block mined to the first address of
the account shows in its balance, with the port of the RPC line above
(`bitcoin-cli` prints JSON, which is left out here):

```console
$ bitcoin-cli -regtest -datadir=index/node -rpcport=42489 createwallet w
$ bitcoin-cli -regtest -datadir=index/node -rpcport=42489 generatetoaddress 1 bcrt1q7zp7skc27tyywn7g6w6z6tlsrg6chkcyt8s073
$ curl 'http://127.0.0.1:3000/address/balances?addresses=bcrt1q7zp7skc27tyywn7g6w6z6tlsrg6chkcyt8s073'
[{"address":"bcrt1q7zp7skc27tyywn7g6w6z6tlsrg6chkcyt8s073","confirmed":5000000000,"unconfirmed":0,"utxo":1,"txs":1,"received":5000000000}]
```

Ctrl-C stops the indexer, then its node:

```console
^CStopping.
Stopping the node, which writes its data to the drive first: this can take minutes.
The node has stopped.
Stopped.
```

A later start needs no option of wallet mode, and goes on from the last
block that the index read:

```console
$ haskoin-indexer --net btcreg --dir index
The node of the indexer is Bitcoin Core 32.1.0, the bitcoind of the PATH: /usr/local/bin/bitcoind.
Starting the node of the indexer, with its files in /home/u/index/node.
The node is confined: it may write only in its folder, read only there and in the folders of the system, and open no Unix socket (Landlock ABI 8).
Opening the wallet index of 1 account in index.
Serving the wallet index on 127.0.0.1:3000 with 4 cores.
It follows the node through its RPC at http://127.0.0.1:42489, its REST interface and its ZeroMQ notifications.
The indexer hears the node at tcp://127.0.0.1:37709, and reads its whole mempool.
The indexer has the node's mempool: 0 transactions.
The wallet index has the node's chain, up to block 1, and follows the node.
$ curl 'http://127.0.0.1:3000/address/balances?addresses=bcrt1q7zp7skc27tyywn7g6w6z6tlsrg6chkcyt8s073'
[{"address":"bcrt1q7zp7skc27tyywn7g6w6z6tlsrg6chkcyt8s073","confirmed":5000000000,"unconfirmed":0,"utxo":1,"txs":1,"received":5000000000}]
```

## Adding an account

A later start adds the accounts of `--descriptors` that the index does
not follow, after a question. The file may give the accounts of the
index again, in any form, beside the new ones. Here, on the index above,
`both.txt` gives its account and the first `pkh` account of the same
wallet, which no block paid:

```console
$ cat both.txt
wpkh([0d434833/84h/1h/0h]tpubDD7F3M2NNQsKm86zYcfCD8QeTCkYdn92knMsh6AVmro1qkSxbUwrK2QU3p2yysteUPBvFFfxZQQ3zZ8QgkxNC5pntKHL88RW9T8PdVbz53E/<0;1>/*)
pkh([0d434833/44h/1h/0h]tpubDCpmJuXSTGSqj7FF76maHntnD37P3yVbuePVvgRu6NhHZh4uk4LSDYDL4Fsrons99RwNeafoSCi28sa6C6MqVDVNr4X37Kh1A1bmZfm69gm/<0;1>/*)
$ haskoin-indexer --net btcreg --dir index --descriptors both.txt
The node of the indexer is Bitcoin Core 32.1.0, the bitcoind of the PATH: /usr/local/bin/bitcoind.
The index follows this account:
  wpkh [0d434833/84h/1h/0h]
--descriptors adds this account:
  pkh [0d434833/44h/1h/0h]: the index lacks none of its history, and answers it whole at once.
Add this account? [y/N] y
Starting the node of the indexer, with its files in /home/u/index/node.
The node is confined: it may write only in its folder, read only there and in the folders of the system, and open no Unix socket (Landlock ABI 8).
Opening the wallet index of 2 accounts in index.
Serving the wallet index on 127.0.0.1:3000 with 4 cores.
It follows the node through its RPC at http://127.0.0.1:42489, its REST interface and its ZeroMQ notifications.
The indexer hears the node at tcp://127.0.0.1:37709, and reads its whole mempool.
The indexer has the node's mempool: 0 transactions.
The wallet index has the node's chain, up to block 1, and follows the node.
```

A yes writes the accounts in the file `descriptors` of the index, after
the others: each later start follows them all, with or without
`--descriptors`. A no ends the program and changes nothing. Without a
terminal and without `--yes`, the indexer writes the question in its
log, with a line that says that it cannot ask, and goes on with the
accounts that it follows.

Before the question, the indexer looks for the addresses of each added
account among the fingerprints of the addresses that the blocks of the
index have paid. The newest blocks do not count: each start reads them
again, with every account. An account never used is answered whole at
once. An account that those blocks paid is answered too, but the index
lacks the payments of those blocks: it refuses each address that they
paid (`The address ADDRESS is refused: the index read a block that paid
it before it watched the address. …`), and the question says so, with
the command of a new first sync and what it costs on the node:

```
  pkh [0d434833/44h/1h/0h]: the index read blocks that paid this account before it followed it, and refuses the addresses that they paid until a new first sync.
Until a new first sync, hw cannot sync a portfolio that holds an account whose addresses are refused: it says that its network is not synced. The accounts that the index follows already are answered as before.
A new first sync makes them exact: start the indexer again with --new-sync. The node of the indexer deletes its blocks, and needs the whole chain downloaded again: less than 1 MB, and as long as the first sync.
```

`hw sync` then says `not synced` for the network of such a portfolio,
with the refusal, and ends with an error. A wallet of the accounts that
the index followed before syncs as before. A new first sync, at once or
later, reads the whole chain again with every account, and answers each
address ([A new first sync](#a-new-first-sync)).

While a new first sync runs, an account with a past is not added in
place: the index cannot tell whether the sync has read the blocks that
paid it. The question offers to start the sync again from its first
block, with every account, and says what that costs on the node:

```
  pkh [0d434833/44h/1h/0h]: blocks that the index read paid this account, and the new first sync that runs cannot tell whether it has read them already.
To read their whole past, the new first sync starts again from its first block, with every account. The indexer reads the whole chain again from your node: less than 1 MB, a minute or less.
Until it ends, hw cannot sync this wallet: the indexer answers as during its first sync.
Add this account, and start the new first sync again? [y/N]
```

Only a yes at the terminal starts the sync again: `--yes` alone does
not, and `--yes` with `--new-sync` does. Without a terminal, the start
goes on with the accounts that the index follows. An account never used
is added in place during the sync, which reads its whole history.

An account cannot be removed from a wallet index. An account that stays
costs little: about 6 MB of memory, and a few MB on the drive. The node
learns nothing of the accounts, since the index reads whole blocks, and
the index answers an account only to a client that asks about its
addresses. For an account added by mistake, or an extended public key
that must leave the machine, start a new index of the other accounts in
another folder (`--dir`), which reads the whole chain, then delete the
folder of the old index, which holds the extended public key of each
account.

A later start whose `--descriptors` leaves out accounts that the index
follows goes on following them, and says so first. Here `accounts.txt`
gives the `wpkh` account alone, on the index of both accounts above:

```console
$ haskoin-indexer --net btcreg --dir index --descriptors accounts.txt
--descriptors leaves out this account, which the index follows:
  pkh [0d434833/44h/1h/0h]
The index goes on following it: an account cannot be removed from a wallet index. A new index of the other accounts, in another folder, leaves it out, and reads the whole chain.
The node of the indexer is Bitcoin Core 32.1.0, the bitcoind of the PATH: /usr/local/bin/bitcoind.
Starting the node of the indexer, with its files in /home/u/index/node.
The node is confined: it may write only in its folder, read only there and in the folders of the system, and open no Unix socket (Landlock ABI 8).
Opening the wallet index of 2 accounts in index.
Serving the wallet index on 127.0.0.1:3000 with 4 cores.
It follows the node through its RPC at http://127.0.0.1:42489, its REST interface and its ZeroMQ notifications.
The indexer hears the node at tcp://127.0.0.1:37709, and reads its whole mempool.
The indexer has the node's mempool: 0 transactions.
The wallet index has the node's chain, up to block 1, and follows the node.
```

## What the folder of a wallet index holds

| File | What it holds |
|---|---|
| `wallet` | The mode of the folder: the network, the width of the fingerprints, the folder `wallet-N` in use, whether its node still has to start with `-reindex`, and the id of the last request of a new first sync that the index took |
| `index-id` | The id of the index: 32 hex digits, chosen at random at the first start. The node file of its node names it |
| `new-sync-request` | Only in the folder of a program that embeds the indexer, such as hw, once it asked for a new first sync: the id of its last request. The next start begins the sync, unless the file `wallet` holds that id ([Using the indexer as a library](library.md#a-new-first-sync)) |
| `wallet-N` | The wallet index: the accounts (its file `descriptors`, one descriptor a line with its checksum), the history of the accounts, the addresses that it watches, and the fingerprints of every address that the chain has paid. A new first sync writes `wallet-N+1`, then deletes `wallet-N` |
| `node` | The files of the node that the indexer runs, unless `--node-data` gives another folder |
| `deleting` | Only while a program that embeds the indexer deletes the index, or after such a deletion that stopped before its end: every start refuses the folder while it is there. Delete the folder |

The folder and its files are its owner's only (mode 700 and 600), as
`~/.hw`: they give every address of the wallet. On testnet4, at the end
of its first sync, the wallet index of two accounts with five
transactions took 71 MB, and one of 400 addresses with 103,451
transactions 127 MB. On Bitcoin mainnet, the wallet index of three
accounts took 7.47 GB at the end of its first sync. Most of it is the
set of fingerprints of the addresses that the chain has paid: 7.17 GB
on Bitcoin mainnet, where the chain has paid 1.58 billion addresses, so
about 36 bits for each fingerprint of the default width, 64 bits.

A copy of the folder, such as a backup that is restored or a move to
another drive, is the same index: its node, in the folder `node` or in
the folder of `--node-data`, notes the id of `index-id`, so the copy
runs that node with no question. Two copies cannot run one node at once:
the second is refused while the first runs. A copy without its folder
`node` runs a new node, which downloads the chain again.

## The node of wallet mode

The node that the indexer runs in wallet mode is the one of the whole
index ([The node that the indexer runs](managed-node.md)), with three changes: it
deletes no block by itself (`prune=1`), and the indexer deletes the
blocks that it has read, behind its index; it serves the blocks through
its REST interface; and its cache of coins is 450 MiB. When the node
holds more than 8 GB of blocks that the index has not read yet, the
indexer turns the node's network off until it has read them, and on
again. It does the same with a node of `--node` that has `prune=1`. If
the indexer is killed (`kill -9`, or a crash) while it holds the
network of such a node of yours off, the node stays offline
until the indexer starts again, which turns the network on first, or
until the node restarts. A stop by Ctrl-C or `SIGTERM`, or on a failure,
turns it on before the program ends. Before the first start, the
indexer compares the free room with the peak that it expects of the
first sync:

| Network | The node | The wallet index |
|---|---|---|
| `btc` | 22 GB | 9 GB |
| `btctest4` | 2 GB | 1 GB |
| `bch` | 10 GB | 6 GB |
| `bchtest4` | 1 GB | 3 GB |

Measured on 2026-12-14 with version 0.1.0: on Bitcoin, a first sync with
the node that the indexer runs took 19.3 GB for the node and 7.4 GB for
the wallet index at their peak, 26.7 GB together. On Bitcoin Cash, the
wallet index of a first sync from a node that has the chain took 1.96 GB
at its peak. The table keeps room for more: the chains grow, and the
room of Bitcoin Cash counts full blocks of 32 MB, which are rare today.

With `--node`, the drive of the index needs the room of the wallet index
only. The wallet index counts the outputs of its newest blocks, up to
243, in a file of its folder whose name is deleted at once, so that `ls`
does not show it: up to about 1.1 GB with blocks of 32 MB of Bitcoin
Cash, and 0.33 GB at most on Bitcoin. While the index is more than 4,032
blocks behind the node's best block, as in a first sync from a node that
has the chain, it keeps up to 531 of them, so that it writes its files
less often: up to about 2.4 GB on Bitcoin Cash, and 0.72 GB on Bitcoin,
which the table counts. A start deletes what a stop left of it.

The program maps that file into its memory. An error of the drive on
that file ends the program at once, with the signal `SIGBUS` and no
line of its own: a later start reads those blocks again from the node.

The folder of a node that holds the blocks of another, such as the node
of a whole index given with `--node-data`, can serve wallet mode: the
question before the first sync then says that the node will delete
them, and a later start asks a question of its own. Only an answer at a
terminal says yes to it, never `--yes`: on mainnet, those blocks took
days to download. Without a terminal, the start stops with the exit
code 1, after the question in its log, and deletes no block. The node of
another wallet index does not serve a first sync, as it has deleted
blocks: the index stops with a line that says so. Delete that folder,
once no index uses it, and start again.

With `--node DIR`, wallet mode uses a node that you run. That node must
answer REST (`rest=1` in its `bitcoin.conf`), and either keep every
block or delete them only when asked (`prune=1`): a node with
`prune=550` or more deletes blocks that the indexer has not read yet,
and is refused. The indexer deletes the blocks of a node with `prune=1`
as it does with its own, and the first question says so. It never
deletes a block of a node that keeps them all. A node that Bitcoin Core
started from a snapshot of the unspent outputs (`loadtxoutset`) is
refused until it has validated the chain below the snapshot: it does
not hold those blocks before.

A node of `--node` with `prune=1` serves one wallet index. Each index
deletes the blocks that it has read, so a second index on the node would
lose the blocks that it has not read yet. Before the indexer deletes a
block of such a node, it writes the id of its index (the file `index-id`
of the folder of the index) in the file `indexer-wallet` of the node's
folder `DIR`, and it checks that file again before each deletion. A
start of another index on that node is refused with the exit code 1,
before its question. Of two first starts at the same moment, one claims
the node, and the other stops with the same sentence when its first sync
starts. A copy of the folder of the index has its id: while the index
runs on the node, a copy that starts there stops with the exit code 1,
before it changes the node, as two copies would each delete the blocks
that they have read. So does any other index while the index runs, also
after `indexer-wallet` was deleted: the running index locks the node's
folder. Only you free the node: delete `indexer-wallet` once
the index that it names is deleted, or follows another node. A node that
keeps its blocks serves any number of indexes, and the indexer writes
nothing in its folder.

The indexer deletes the blocks of a node with `prune=1` only when it can
write that file. The node's RPC must be on the loopback (`localhost`,
`127.0.0.1` or `::1`), the indexer must be able to write in `DIR`, and
`DIR` must be the node's data folder: the node must write its log there
(no `-debuglogfile` elsewhere). Otherwise the start is refused, with the
reason.

Each start, with either node, refuses a node of another network than
`--net`, by its block 0 and the name of its chain: with `--node`, before
any question and before any file of the index. This is not the refusal
of a folder of `--node-data` that holds the blocks of another network
([Its files](managed-node.md#its-files)): that one reads the files of a folder before the indexer
starts its node there; this one asks a node that answers. The indexer
checks it again while it runs: when the node restarts, or another node
answers on its port, the indexer checks the node's network and its kind
as at a start, and stops on a node that a start refuses. It also stops
before it would prune, or turn off or on the network of, a node of
another network.

## What wallet mode answers

Wallet mode answers the routes of the whole index ([Routes](routes.md)), with the
same JSON, for the addresses of its accounts: the balances, the
transactions and the unspent outputs, from the blocks and from the
mempool, and each transaction of the wallet. An address that no block
has paid is answered as never used, as the whole index answers it. Any
other address or block is refused, with the error of haskoin-store for
an error of the user and a sentence that says why: an empty answer would
tell haskoin-wallet that an address was never used, and hide its coins.
The id of a transaction that the index does not hold is left out of the
answer, and not refused, as the whole index and haskoin-store leave it
out: a transaction of another wallet, and one that no block and no
mempool has. `POST /transactions` publishes through the node as in the
whole index. The id of a transaction that the node took is left out the
same way until the indexer hears of the transaction from the node, a
moment later: haskoin-wallet asks for it again until it is listed, as
with haskoin-store.

Until its first sync has ended, and during a new first sync, the index
has not read every block of the node's chain, and an address whose
blocks it has not read would look never used. So wallet mode then
refuses every question about addresses and transactions, the
transactions of a block, and `POST /transactions`, from the first start
to the end of the sync, also after a stop and a later start:

```console
$ curl 'http://127.0.0.1:3000/address/balances?addresses=bcrt1q7zp7skc27tyywn7g6w6z6tlsrg6chkcyt8s073'
{"error":"user-error","message":"The wallet index is in its first sync. The node downloads the chain: the wallet index reads each block that the node gets, and has the node's chain once the download ends. The wallet index has read up to block 1000 of 2000. It answers questions about addresses and transactions once it has the node's chain: /health says when."}
```

The sentence says how far the index has read of the node's best
header, and while the node downloads the chain, it says so (`The node
downloads the chain: …`). While a new first sync waits for a node of
yours, it says why, in the words of the log. The blocks that the index
has read are answered meanwhile. `/health` is not healthy (503) until
the sync has ended, whatever the height. In the place of its checks of
the node, the blocks and the mempool, it then has a check of the type
`preparation`, as a Haskoin Store that builds its database, with the
same sentence, but for its last part: a client that waits until
`/health` is healthy never meets the refusal. haskoin-wallet asks
`/health` before any other question, so it does not sync until the sync
has ended. A later start of an index whose sync has ended answers at
once, while it reads the blocks that came meanwhile: `/health` says so
in its check of the node, which fails until the indexer follows the
node.

Wallet mode listens on 127.0.0.1 only, and refuses `--host`: its
answers are those of one wallet, which no other machine may ask.

`--fingerprint-bits` sets the width of the fingerprints, at the first
start only. A fingerprint of an address that no block paid may be the
fingerprint of one that a block did: the indexer then refuses that
address, as one whose history it lacks. With 64 bits, this happens to
one address in 12 billion on mainnet of Bitcoin; each byte less makes it
256 times more likely, and takes 8 bits less a fingerprint.

### When haskoin-wallet can sync

`/health` says in each state whether the answers are complete for a
wallet ([What haskoin-wallet does with the report](routes.md#what-haskoin-wallet-does-with-the-report)).
haskoin-wallet syncs only when every check passes and `restoring` of the
check `mempool` is false. A state that is only not `synced` never
occurs: each state whose answers may lack an unconfirmed transaction
fails a check or says `restoring`.

| State of wallet mode | What `/health` says | Can haskoin-wallet sync? |
|---|---|---|
| The first sync, or a new one, has not ended | 503: the check `preparation` fails | No, and the answers refuse the questions |
| The index reads the blocks of a start | 503: the check `node` fails (`checking`) | No |
| The indexer does not hear the node, or the RPC does not answer | 503: the check `node` fails | No |
| The indexer reads the node's whole mempool, after a start or a lost message, or waits for a node that still loads its own after its start | 200, `restoring` | No |
| Transactions of the node's mempool wait for an output that they spend | 200, `restoring`, with their count in `held` | No |
| The node is behind the index: the answers leave its mempool out | 200, not `synced`, `restoring`, the check `wallet` degraded | No |
| The node disagrees with itself: the index stays at its best block | 200, `restoring`, the check `wallet` degraded | No |
| The follower stopped for good | 503: the check `node` fails (`stop`) | No |
| The index refuses addresses | 200, the check `wallet` degraded | Yes, but a sync that asks a refused address fails on the refusal |
| The indexer follows the node | 200 | Yes |

## A new first sync

A new first sync reads the whole chain again, from its first block, in
the folder of the index. The index needs one when a line of the program
or a refusal of an address says so, as in these cases:

- The node's chain parted from the index's below the blocks that the
  index can undo: the 288 newest on a node that keeps its blocks, and
  those above the blocks that a pruned node has deleted. The program stops,
  with `The wallet index stopped. The node's chain parts from the
  index's above height HEIGHT, below the folds that the index can undo.
  …`. When the reorganisation replaced the block 100 below the last
  block that `hw` synced, `hw sync` refuses the indexer, as a server on
  another chain: after the new first sync, `hw sync --network NETWORK
  --new-chain` takes the new chain.
- A node of `--node` with `prune=1` deleted blocks that the index had
  not read: the program stops, with `The node has deleted its blocks
  below height HEIGHT, but the index has read the blocks up to height
  HEIGHT only: …`.
- An address is refused because `the index read a block that paid it
  before it watched the address`: the window of its chain had not
  reached it yet, or its account was added later ([Adding an
  account](#adding-an-account)). The check `wallet` of `/health` and a line of the log say
  how many addresses are refused.

Each of these lines ends with the command, and with what the sync costs
on the node: the node that the indexer runs downloads the whole chain
again; the index reads the whole chain again from a node of yours that
keeps its blocks; a node of yours with `prune=1` must be started again
with `-reindex`, which downloads the whole chain again, and the index
waits for it.

`--new-sync` starts one, at a later start, after a question.
On the node that the indexer runs, here on regtest:

```console
$ haskoin-indexer --net btcreg --dir index --new-sync
The node of the indexer is Bitcoin Core 32.1.0, the bitcoind of the PATH: /usr/local/bin/bitcoind.
A new first sync reads the whole chain again, from its first block, for this account:
  wpkh [0d434833/84h/1h/0h]
The node of the indexer deletes its blocks, and needs the whole chain downloaded again: less than 1 MB, and as long as the first sync.
Until it ends, hw cannot sync this wallet: the indexer answers as during its first sync.
Start a new first sync of this account? [y/N] y
Starting a new first sync of the wallet index in index/wallet-2.
The node of the indexer starts with -reindex: it deletes its blocks, and downloads the whole chain again.
Starting the node of the indexer, with its files in /home/u/index/node.
The node is confined: it may write only in its folder, read only there and in the folders of the system, and open no Unix socket (Landlock ABI 8).
Opening the wallet index of 1 account in index.
Serving the wallet index on 127.0.0.1:3000 with 4 cores.
It follows the node through its RPC at http://127.0.0.1:42489, its REST interface and its ZeroMQ notifications.
The indexer hears the node at tcp://127.0.0.1:37709, and reads its whole mempool.
The new first sync has read the node's whole chain, to height 1: it has ended.
The indexer has the node's mempool: 0 transactions.
The wallet index has the node's chain, up to block 1, and follows the node.
```

A yes writes a new wallet index, `wallet-2` here, beside the one in
use. It keeps the accounts, how far each chain of addresses is used,
the fingerprints of the addresses that the chain has paid, as links to
the same files, and the ids of the transactions that the index
answered; nothing else. A rewrite of the file `wallet` then
makes it the index in use, and the indexer deletes the one before. A
stop at any moment leaves one of the two whole: the next start deletes
the other.

The node that the indexer runs starts with `-reindex`, once: a stop of
the program or of the node during the download does not start it with
`-reindex` again. The indexer reads the blocks of a node of `--node`
that keeps them all again, and deletes none. A node of `--node` with
`prune=1` has deleted its old blocks, and the indexer never restarts
it: the indexer waits, and says `The node has deleted its blocks below
height HEIGHT, and the new first sync reads every block: start the node
again with -reindex, …` until you do.

While the sync runs, the routes refuse every question about addresses
and transactions, as during the first sync ([What wallet mode
answers](#what-wallet-mode-answers)), and `hw sync` does not sync this wallet. The sync
ends once the index has the node's best block, the node has every block
of its headers, and the indexer has read the node's whole mempool. A
transaction that the index answered before, and that the sync found in
no block, is answered as gone from then on. If
the node's chain is shorter than the index's was, the sync waits for it,
says so in the log, and `/health` says so until it ends.

## Building a wallet index again

A new first sync cannot mend an index with a damaged file, as it keeps the
files that say which addresses the chain has paid. Such an index must be
built again from nothing, and so must one of a version of the indexer from
before the checksums. The program ends with the exit code 78 and a line that
says so ([Messages](messages.md)).

The accounts are in the file `descriptors` of the index, in the folder that
the line `live` of the file `wallet` names. **Copy that file first**, to a
folder outside the index, and keep it private and safe: the index may be
the only other place that holds all of them. Then stop the indexer, delete
the folder of the index, and the folder of `--node-data` if you gave one,
and start it with the copy:

```console
$ grep live index/wallet
live wallet-1
$ cp -p index/wallet-1/descriptors descriptors
$ rm -r index
$ haskoin-indexer --net btcreg --dir index --wallet --descriptors descriptors
```

This is a first start, with its questions and its first sync. The options
of the first start are given again, such as `--fingerprint-bits`. The node
that the indexer runs, in the folder `node` of the index or in that of
`--node-data`, must be deleted with the index: it has deleted the blocks
that the index read, and a first sync reads every block. The new node
downloads the whole chain again.

A node of yours, given with `--node`, stays as it is. If it has `prune=1`,
start it again with `-reindex`, as the first sync reads every block, and
delete the file `indexer-wallet` in its folder, which names the index that
you deleted.

## Answers during a new first sync

hw cannot sync the wallet while its index runs a new first sync, which
takes as long as the first sync. To keep the answers meanwhile, a
second indexer does the sync in another folder while the first goes on
answering, then takes its place. That costs, for the time of the sync, a second index on
the drive, and a second node that downloads the whole chain, or a second
read of the blocks of a node of yours that keeps them. It works while
the first index answers: an account added with a past, or an address
refused for a payment far past the window. After a stop for a
reorganisation deeper than the index can undo, or for blocks that the
node deleted before the index read them, the first answers no more.

Here the index of the examples above is in `index` and answers on port
3000. The line `live` of the file `wallet` names the wallet index in
use, whose file `descriptors` holds every account. The second indexer
starts in a folder and on a port of its own, with those accounts and any
account to add, and asks the questions of a first start, whose lines
are left out here:

```console
$ grep live index/wallet
live wallet-1
$ haskoin-indexer --net btcreg --dir index-2 --port 3001 --wallet --descriptors index/wallet-1/descriptors
```

It runs a node of its own, beside the node of the first: the node that
the indexer runs keeps its files in the folder of its index, takes free
ports, and listens to no peer, so two of them run on one machine. hw
syncs through the first meanwhile, whose first sync has ended. The
second refuses every question about addresses and transactions until
its own has, and is ready when its `/health` answers 200, which hw
checks before each sync; then hw can sync through it:

```console
$ curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:3001/health
200
$ hw setconfig --host btcreg=http://127.0.0.1:3001/
host-btcreg: http://127.0.0.1:3001/
Written to /home/u/.hw/config.toml
```

Then stop the first (Ctrl-C), and delete its folder, with its node:
`rm -r index`. Or, in place of `hw setconfig`, stop the first and start
the second on the port that hw names already: `haskoin-indexer --net
btcreg --dir index-2`.

A node of yours that keeps its blocks (no `prune` setting) serves both
indexers: give the second the `--node` and `--node-rpc` of the first. A node of yours
with `prune=1` has deleted the old blocks that the second reads, and
serves one wallet index only: the second is refused with `The node in
DIR deletes its blocks on request (prune=1), and serves the wallet index
ID: …`. Give the second a node of its own (no `--node`) or a node that
keeps its blocks. Once the first folder is deleted, delete the file
`indexer-wallet` in the folder of the pruned node, as that line says,
to free the node for another index.
