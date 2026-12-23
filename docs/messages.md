# Messages

The program prints these lines on its standard output:

| Line | When |
|---|---|
| `A node of NET has its files in DIR. …`, `A node of NET or of NET has its files in DIR: the files of these networks look the same. …`, `This machine has PROGRAM: PATH. …`, each with `Run a node of its own? [y/N]` | The indexer is about to start its first node, and a node of the network has its files in `~/.bitcoin`, or the `PATH` has a `bitcoind` of the program of the network: [What a start does](managed-node.md#what-a-start-does) |
| `The bitcoind of the PATH, PATH, is PROGRAM VERSION, and --net NET is CHAIN: the indexer does not run it.`, `The bitcoind that the indexer downloaded, PATH, is …` | The indexer runs its node, and passes over a `bitcoind` of the other chain: [What a start does](managed-node.md#what-a-start-does) |
| `The machine has no bitcoind of Bitcoin Core. The indexer can download Bitcoin Core 32.1 for its node: N MB, from URL. …`, `… of Bitcoin Cash Node. The indexer can download Bitcoin Cash Node 29.2.0 …`, `Download it? [Y/n]` | The indexer runs its node, and finds no `bitcoind` of the program of the network: [The Bitcoin Core that the indexer downloads](node-downloads.md#the-bitcoin-core-that-the-indexer-downloads), [The Bitcoin Cash Node that the indexer downloads](node-downloads.md#the-bitcoin-cash-node-that-the-indexer-downloads) |
| `Downloading Bitcoin Core 32.1.`, `Downloading Bitcoin Cash Node 29.2.0.` | The answer was a yes, or the Enter key alone |
| `Downloaded N MB.` | The archive is on the drive, not checked yet |
| `Its SHA-256 is the one that the indexer holds for this archive: HASH.` | The archive is the one expected, and its `bitcoind` is kept |
| `The node of the indexer is PROGRAM VERSION, the bitcoind of --bitcoind: PATH.`, `… the bitcoind of the PATH: PATH.`, `… the bitcoind that the indexer downloaded: PATH.` | Each start with a node of the indexer: the program that it runs, as its `--version` names it |
| `The node of the indexer is the bitcoind of --bitcoind: PATH. It does not name itself PROGRAM: its --version says "LINE".`, `… its --version says nothing.` | The same, for a `bitcoind` that names neither program: the indexer runs it |
| `Starting the node of the indexer, with its files in DIR.` | The indexer starts its node |
| `The node is confined: it may write only in its folder, read only there and in the folders of the system, and open no Unix socket (Landlock ABI N).` | The indexer starts its node, confined: [What the node may reach](managed-node.md#what-the-node-may-reach). On a processor for which the indexer has no filter of Unix sockets, `… and read only there and in the folders of the system (Landlock ABI N). On this processor, the indexer has no filter of Unix sockets: through them, the node can still reach the services of this user's session.` |
| `The node of the indexer runs already, with its files in DIR: the indexer uses it.` | The node outlived an indexer that was killed |
| `The node is starting: WHAT` | The node loads its files before its RPC answers; WHAT is what the node says, such as `Verifying blocks…` |
| `The node downloads and checks the chain before the indexer builds its index: hours on mainnet, and days on a slow machine or line. A stop keeps what the node has.` | No index yet, and the node of the indexer does not have the chain |
| `The node has checked P% of the chain, up to block HEIGHT of HEIGHT.` | A hundredth more of the first download |
| `The node has the chain: blocks 0 to HEIGHT.` | The first download is over |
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
| `It follows the node through its RPC at URL and its ZeroMQ notifications.` | The server listens |
| `Stopping.` | A signal stops the program |
| `Stopping the node, which writes its data to the drive first: this can take minutes.` | The indexer stops its node |
| `The node has stopped.` | The node of the indexer has ended |
| `Stopped.` | The program ends after a signal |

It prints these on its standard error, and ends with the exit code 78
(`EX_CONFIG`), on which a service manager should not start it again
([Check the database](running.md#check-the-database)):

| Line | Why |
|---|---|
| `Cannot follow the chain: FILE is damaged: its checksum is SUM, and the manifest says SUM. The index must be built again: stop the indexer, delete everything in its folder except the folder node, and start it again.` | A fold or a join of the whole index found a file that changed on the drive since it was written. Nothing was written from it, and no start can mend it. `--check-database` finds every damaged file. The folder `node` holds the node of the indexer, whose blocks the new index is built from: keep it |
| `The wallet index stopped. FILE is damaged: its checksum is SUM, and the manifest says SUM. The index must be built again. First copy the file DIR/wallet-N/descriptors, which holds its accounts, to another folder, and keep the copy. Then stop the indexer, delete the folder of the index, and the folder of --node-data if you gave one, as its node has deleted its blocks, and start it again with --wallet --descriptors and the copy.` | The same of a wallet index, found by a fold, an undo or a merge of its seen set: [Building a wallet index again](wallet-mode.md#building-a-wallet-index-again) |
| `The wallet index in DIR/wallet-N is of an earlier version of the indexer, which kept no checksums of its files, and this version cannot use it. The index must be built again. First copy the file DIR/wallet-N/descriptors, …` | A start on a wallet index from before the checksums. It starts no node and changes nothing. The end of the line is that of the line above |

It prints these on its standard error, and ends with the exit code 1:

| Line | Why |
|---|---|
| `Another indexer runs on this folder.` | Another indexer of this machine runs on the folder of the index: [One indexer on a folder](running.md#one-indexer-on-a-folder) |
| `A deletion of the index in DIR stopped before its end: the folder holds a part of the index only, which no start uses. Delete the folder DIR.` | A start on a folder that holds the file `deleting`: a program that embeds the indexer started to delete the index there, and stopped before its end ([Deleting an index](library.md#deleting-an-index)) |
| `Another indexer runs the node in DIR: two indexers cannot share one node. Give this one another folder for its node with --node-data, or stop the other.` | Another indexer runs its node in the data folder of the node of this one |
| `Another indexer uses the folder DIR, as its index or for the temporary files of its first build, and two first builds in one folder delete each other's files. Give this one another folder with --temp, or start it when the other build is done.` | The folder of `--temp` is in use |
| `The indexer cannot use PATH, which keeps a second indexer off the folder DIR: WHY.` | The lock file of a folder cannot be made or opened, such as a file `lock` of another user, or a folder that cannot be made |
| `The indexer cannot lock the folder DIR: WHY. Nor can it lock PATH in its place: WHY. It does not start without a lock, which keeps a second indexer of this machine off the folder.` | Neither the filesystem of the folder nor the home folder can lock |
| `No block files in BLOCKS: give the data folder of a Bitcoin Core node of NET with --node.`, `… of a Bitcoin Cash Node node of NET with --node.` | No `blk*.dat` in the folder of the block files |
| `The bitcoind of --bitcoind, PATH, is PROGRAM VERSION, and --net NET is CHAIN: give the bitcoind of PROGRAM, or leave the option out, and the indexer finds or downloads one.` | `--bitcoind` names the program of the other chain ([What a start does](managed-node.md#what-a-start-does)) |
| `The node at URL is Bitcoin Cash Node VERSION, and --net NET is Bitcoin: give the data folder and the RPC of a node that runs Bitcoin Core.` | The node names itself Bitcoin Cash Node ([The version](own-node.md#the-version)) |
| `The node at URL is Bitcoin Core VERSION, and --net NET is Bitcoin Cash: give the data folder and the RPC of a node that runs Bitcoin Cash Node.` | The node names itself Bitcoin Core, and the network is of Bitcoin Cash |
| `The node at URL is Bitcoin Cash Node VERSION, and --net NET is Bitcoin: give the indexer the bitcoind of Bitcoin Core with --bitcoind PATH.`, `… is Bitcoin Core VERSION, and --net NET is Bitcoin Cash: give the indexer the bitcoind of Bitcoin Cash Node with --bitcoind PATH.` | The node that the indexer runs names itself the program of the other chain |
| `The block files in BLOCKS hold the chain of Bitcoin Cash: their block 478,559 is HASH, the first block of Bitcoin Cash after its split from Bitcoin, and --net btc is Bitcoin. Give the data folder of a node that runs Bitcoin Core.` | The files of the node hold the chain of Bitcoin Cash, whatever the node says of itself: at the first build, after `The build stopped: `, or at a start ([The version](own-node.md#the-version)) |
| `The block files in BLOCKS do not hold the chain of Bitcoin Cash, which --net bch names: their block 478,559 is HASH, and the one of Bitcoin Cash is HASH, its first block after its split from Bitcoin. Give the data folder of a node that runs Bitcoin Cash Node.` | The same for `--net bch` on the files of Bitcoin |
| `The option --node-rpc is wrong: WHY.` | The address of the RPC cannot be read |
| `The options --node and --node-data cannot be given together: …`, `The options --node and --bitcoind cannot be given together: …` | `--node` names a node that you run, and the other option is for the node that the indexer runs |
| `The option --node-rpc needs --node DIR: …` | The indexer reaches the node that it runs with no option |
| `Nothing was started. To use your node, start the indexer with --node DIR.`, with the folder of the node, or with `, the data folder of the node.` when the indexer does not know it | The answer to `Run a node of its own? [y/N]` was not a yes |
| `A node of NET has its files in DIR, and the indexer cannot ask whether to use it: its standard input is not a terminal. Give --node DIR to use that node, or --node-data DIR to have the indexer run a node of its own in DIR.`, `A node of NET or of NET has its files in DIR, and …` | The indexer would ask about the files in `~/.bitcoin`, and has no terminal |
| `This machine has PROGRAM, PATH, and the indexer cannot ask whether you run a node of NET with it: its standard input is not a terminal. Give --node DIR to use a node that you run, with its data folder, or --node-data DIR to have the indexer run a node of its own in DIR.` | The indexer would ask about the `bitcoind` of the `PATH`, and has no terminal |
| `The drive of DIR has N GB free. …`, `The drive of DIR has N GB free, and …` | The drive is too small for the node of the indexer, for the first build, or for both: [Room on the drive](managed-node.md#room-on-the-drive) |
| `The option --bitcoind names no program that this user can run: PATH.` | No such file, or a file that is no program |
| `Nothing was downloaded. Install Bitcoin Core 32.1 yourself, and give its program with --bitcoind PATH.`, `… Install Bitcoin Cash Node 29.2.0 yourself, …` | The answer to `Download it? [Y/n]` was not a yes |
| `The machine has no bitcoind of Bitcoin Core, and the indexer cannot ask whether to download Bitcoin Core 32.1: its standard input is not a terminal. Start the indexer once in a terminal to answer, or install Bitcoin Core 32.1 yourself and give its program with --bitcoind PATH.`, the same for Bitcoin Cash Node 29.2.0 | The indexer would ask before a download, and has no terminal |
| `The indexer knows no archive of Bitcoin Core 32.1 for this machine (ARCH). Install Bitcoin Core 32.1 yourself, and give its program with --bitcoind PATH.`, the same for Bitcoin Cash Node 29.2.0 | The machine has no `bitcoind` of the program, and is not x86-64, 64-bit ARM or 64-bit RISC-V for Bitcoin Core, or not x86-64 or 64-bit ARM for Bitcoin Cash Node |
| `The archive of Bitcoin Core cannot be downloaded from URL: WHY. Install Bitcoin Core yourself and give its program with --bitcoind PATH, or try again.`, the same for Bitcoin Cash Node | The download failed |
| `The archive from URL has the SHA-256 FOUND, and the indexer holds EXPECTED for it: it is not the release that the indexer knows. Nothing of it was kept.` | The archive is not the one that the indexer expects: [The Bitcoin Core that the indexer downloads](node-downloads.md#the-bitcoin-core-that-the-indexer-downloads), [The Bitcoin Cash Node that the indexer downloads](node-downloads.md#the-bitcoin-cash-node-that-the-indexer-downloads) |
| `The archive from URL has the right SHA-256, but the indexer cannot take bitcoind out of it: WHY.` | The archive cannot be read |
| `The indexer cannot write PATH: WHY.` | The folder of the program that the indexer downloads cannot be written |
| `The indexer cannot run PATH: WHY.` | The program `bitcoind` cannot be started |
| `The indexer cannot run PATH: it cannot be confined: STEP failed (WHY). To run a node yourself instead, give its folder with --node.` | The system has Landlock, and refuses a step of the confinement of the node: [What the node may reach](managed-node.md#what-the-node-may-reach). STEP is a call of the system, such as `landlock_restrict_self`, or `the rule of PATH` |
| `The indexer cannot use the folder DIR for its node: WHY.` | The data folder of the node cannot be made |
| `The folder DIR holds the blocks of a node of another network, in BLOCKS, and none of NET. The indexer runs its node of NET in a folder of that network only: give it another folder with --node-data.` | The data folder of the node that the indexer runs, as `--node-data` gives it most often, is the folder of a node of another network: [Its files](managed-node.md#its-files) |
| `The node refuses every call of the indexer: its release of Bitcoin Cash Node is past its date of expiry, and the indexer cannot build its index without it. Give the indexer the bitcoind of a newer release with --bitcoind PATH, or update the indexer, whose newer releases download a newer Bitcoin Cash Node.` | The node of the indexer is past its date of expiry at a first start, before it has the chain; the indexer stops it first |
| `The node ended as it started, and said: LINE` | The node of the indexer ended before its RPC answered; LINE is the last that it wrote, such as `Error: Cannot obtain a lock on directory DIR. Bitcoin Core is probably already running.` |
| `The build stopped: WHY.` | The first build failed; WHY says how |
| `Cannot open the index: WHY.` | A file of the index is missing or does not match the manifest |
| `Cannot open the index: The node's files do not hold the last settled block at its place, in file N at byte B: WHY. The index was built from the files of another node or of another network, or the node was reindexed after the build. Give the folder of this node's index with --dir, or a new folder, where the indexer builds one.` | `--dir` names the index of another node, or of another network, such as an index of `btcreg` given to a start with `--net bchreg`; or the node was reindexed ([A reindex of the node](own-node.md#a-reindex-of-the-node)). The indexer does not change the index |
| `The index in DIR is not one of the network NET: its first block is another.` | The index was built for another network |
| `Cannot follow the chain: WHY` | The follower cannot go on, at the start or while it serves; the server stops first. For a damaged file, the exit code is 78 (above) |
| `Cannot serve on ADDRESS:PORT: WHY.` | The address or the port cannot be used. A port where a server listens ends the start before the node starts, or before the build with `--node` |

It writes these lines on its standard error, at its start and while it
serves, but goes on:

| Line | When |
|---|---|
| `The node is not confined: this system does not give Landlock (WHY), and the node may read and write every file of this user.` | The indexer starts its node on a system without Landlock: [What the node may reach](managed-node.md#what-the-node-may-reach). WHY is the system's reason, or `a filter of system calls ends a process that asks for it` |
| `The filesystem of DIR cannot lock: WHY. The indexer locks PATH in its place, which keeps a second indexer of this machine off the folder, and not one of another machine.` | The folder is on a filesystem that cannot lock: the indexer locks a file of `~/.haskoin-indexer/locks` only ([One indexer on a folder](running.md#one-indexer-on-a-folder)) |
| `The indexer cannot lock PATH: WHY. It locks the folder DIR by its own lock file only, which keeps a second indexer of this machine off the folder while that filesystem can lock.` | The home folder cannot hold the lock files |
| `The node is Bitcoin Core VERSION, and the indexer is checked against Bitcoin Core 32.1 only. It goes on, but another version can change the formats of the block and undo files, which are internal to Bitcoin Core: the index could be wrong, or the indexer could stop on files that it cannot read.` | The node is another release than 32.1 ([The version](own-node.md#the-version)). Once for each version that the node gives |
| `The node names itself AGENT, which is not Bitcoin Core, and the indexer is checked against Bitcoin Core 32.1 only. It goes on, but another node can write its block and undo files in other formats: the index could be wrong, or the indexer could stop on files that it cannot read.` | The user agent of the node has another name than `Satoshi`, or a second part, such as `/Satoshi:32.1.0/Knots:20251110/`: Bitcoin Core gives one part, such as `/Satoshi:32.1.0/` |
| `The node is Bitcoin Cash Node VERSION, and the indexer is checked against Bitcoin Cash Node 29.2 only. …`, `The node names itself AGENT, which is not Bitcoin Cash Node, …` | The same on Bitcoin Cash: Bitcoin Cash Node gives `/Bitcoin Cash Node:29.2.0/`, and may add a comment in parentheses |

`Cannot follow the chain` ends the program for a reason that no later try
can mend. When WHY ends with `Build the index again.`, the node
reorganised deeper than the 100 blocks that the indexer keeps in memory,
or the node's files no longer hold the blocks of the index, as after a
reindex. `The build stopped: The manifest of the index is refused: the
index is in version N of the format of its files, and this indexer reads
version 1 only. Build the index again.` says that another version of the
indexer built the index, whose files this one cannot read. The indexer
does not delete its index by itself: to build it again, delete everything
in the folder of the index except the folder `node`, which holds the node
of the indexer and its blocks, or give another folder with `--dir`, and
start the indexer. For other reasons, such as files of the node that were
replaced, a new start checks the files again.

`Cannot follow the chain: The index and the undo data of the node do not
agree: …` says that a new block spends an output of a transaction that the
index does not have in the block that the undo data names. A file of the
index is damaged, or the undo data is wrong, or it is that of a rival block
with the same parent; the indexer cannot tell which. Stop it and run
`haskoin-indexer --check-database`
([Check the database](running.md#check-the-database)):

- If it names a damaged file, build the index again, as above.
- If every file is sound, start the indexer again once the node has a newer
  block: the chain with the most work then tells rival blocks apart.
- If the line comes again, build the index again: the check does not cover
  its flat files. If it still comes, the undo files of the node are wrong:
  run the node once with `-reindex`, and build the index again after it.

While it serves, it writes these lines on its standard error:

| Line | When |
|---|---|
| `Block HEIGHT joined the chain.`, `Blocks FIRST to LAST joined the chain.` | The node's files hold new blocks of the best chain |
| `Blocks FIRST to LAST left the chain.` | The node reorganised: these blocks are no longer in the best chain. Or the node is behind, below these blocks on the same chain, as when it starts after a kill and connects its last blocks again: the blocks join again as the node connects them, with `joined the chain`, and `/health` fails meanwhile |
| `The blocks up to HEIGHT are settled in the files of the index.` | The indexer wrote 144 blocks from memory into its files, about once a day |
| `The base and recent files of the index are joined into new base files, up to block HEIGHT.` | The files that the daily writes made grew to 2 GiB, and the indexer joined them into its large files, which it wrote again: see `--dir` for the room it takes |
| `The base and recent files of the index are not joined: the join needs N GB on the drive, and N GB are free. The index goes on with its recent files, and the join is tried again after the next fold.` | The drive has not the room for a second copy of the large files of the index and 1 GiB more. The indexer answers as before, and its daily writes take a little longer each day |
| `The indexer cannot join its base and recent files now, and tries again after the next fold: WHY` | The join failed, such as on a read that the system refused; it deleted what it wrote, and the indexer answers as before |
| `The indexer cannot follow the chain now, and tries again later: WHY` | A failure that may pass, such as a read that the system refused; the indexer tries again a minute later, and answers from the blocks it has meanwhile |
| `The node stopped by itself, and said: LINE. The indexer starts it again in N s.` | The node of the indexer ended while the indexer served; `, and said: LINE` is left out when the node wrote nothing |
| `The node did not start: WHY The indexer tries again in N s.` | The program of the node could not be started again |
| `The indexer has started the node again.` | The node of the indexer runs again |
| `The indexer hears the node at ADDRESS, and reads its whole mempool.`, on Bitcoin Cash `The indexer hears the node at ADDRESS, and compares its whole mempool with the node's.` | The indexer subscribed to the node's notifications: at the start, and when the connection comes back |
| `The indexer has the node's mempool: N transactions.` | The whole mempool is read, or compared on Bitcoin Cash. `1 transaction.` for one. `, and N that spend outputs that it does not have.` ends the line when some transactions spend an output that neither the index nor the mempool holds: they are left out |
| `The indexer reads the node's whole mempool again: WHY.` | On Bitcoin: a message of the node was lost, or cannot be read, or the RPC did not give what a message announced, or more than 20,000 messages waited for the indexer, which drops the next ones until it has read them (`more than 20000 messages of the node waited, and the next ones were dropped`): normal while the node downloads the chain, whose mempool is empty. Or the whole index left transactions out, and has followed a new block since (`transactions were left out because the indexer did not have outputs that they spend, and a new block came since`): a block confirmed their parent just before the indexer asked the node for them, and they join now |
| `Messages of the node were lost, and the indexer compares its whole mempool with the node's. The node keeps 1,000 messages at most, so this is expected at each block of more than 1,000 transactions: the log does not say it again until the indexer connects to the node again.` | On Bitcoin Cash: the counter of a message shows that some were lost, or more than 20,000 messages waited for the indexer, which drops the next ones until it has read them. Normal operation: `/health` does not fail for it ([The mempool of Bitcoin Cash](bitcoin-cash.md#the-mempool-of-bitcoin-cash)) |
| `The indexer compares its whole mempool with the node's again: WHY.` | On Bitcoin Cash: the outputs that new transactions spend could not be read |
| `The transactions of the node's mempool could not be read, and are read again in 5 seconds: WHY` | The RPC failed while the indexer read the whole mempool |
| `The outputs that transactions of the mempool spend could not be read: WHY` | A file of the index failed while the indexer read the whole mempool: those transactions are left out |
| `The node publishes no ZeroMQ sequence notifications, …` | The node's `bitcoin.conf` lacks the line `zmqpubsequence=tcp://127.0.0.1:28332`, or has it and another program holds the port: Bitcoin Core then starts without the notifications, and its log has no error about it. The line says to add the line, or to give it another port or stop that program, and to start the node again; meanwhile the indexer looks at the node's files every 5 seconds and has no mempool |
| `The node does not publish the ZeroMQ notifications hashtx and hashblock on one address, which bring the indexer its new transactions and blocks: set the lines zmqpubhashtx=tcp://127.0.0.1:28342 and zmqpubhashblock=tcp://127.0.0.1:28342 in the node's bitcoin.conf, and start the node again. Until then the indexer follows the node's block files every 5 seconds, and compares its mempool with the node's every 30 seconds.` | On Bitcoin Cash: the node publishes neither. When it publishes one, or each on its own address, the line names the one to set: `set the line zmqpubhashblock=ADDRESS`, with the address of the other |
| `The hashtx and hashblock notifications of the node cannot be heard: WHY. …` | On Bitcoin Cash: the node closed the connection, as when it stops, or names an address that the indexer cannot reach; it tries again every 5 seconds |
| `The node refuses every call of the indexer: its release of Bitcoin Cash Node is past its date of expiry. Update the node. Until the node answers again, the indexer follows no new block or transaction, and answers from those that it saw last.` | The node's release expired ([The date of expiry of Bitcoin Cash Node](bitcoin-cash.md#the-date-of-expiry-of-bitcoin-cash-node)). With the node of the indexer, `Give the indexer the bitcoind of a newer release with --bitcoind PATH, or update the indexer, whose newer releases download a newer Bitcoin Cash Node.` replaces `Update the node.`, here and in the two lines below |
| `The node's release of Bitcoin Cash Node expires in N days, on DATE at HH:MM UTC: update the node before then. After that date the node refuses the calls of the indexer, which then answers from the last state that it saw, and /health fails.` | Once a day, from 30 days before the date; `in 1 day`, `in less than a day` at the end |
| `The node's release of Bitcoin Cash Node expired on DATE at HH:MM UTC, and may be out of consensus with the network: update the node.` | Once a day, when the node still answers after its date, as when it runs with `expire=0` |
| `The RPC of the node at URL cannot be reached: WHY. Until it answers, …` | The node is stopped, or its RPC is elsewhere: see `--node-rpc`. Another reason may replace the first sentence: the cookie file cannot be read, or the node refused the credentials |
| `The sequence notifications of the node cannot be heard: WHY. …` | The node names an address of its notifications that the indexer cannot reach; it tries again every 5 seconds |
| `METHOD TARGET: WHY` | A request failed on the side of the server |

A request fails on the side of the server when a file of the index holds
what cannot be right: the client gets a server error, which names no
file. A transaction to publish is another case: `POST /transactions:
cannot publish transaction TXID: The RPC of the node at URL cannot be
reached: Connection refused.`

The lines on the node are the text of the check `node` of `/health` too,
while the trouble lasts. Each is written once when the trouble begins, and the
indexer mends it by itself: it connects again, reads the whole mempool,
and writes the line `The indexer hears the node at ADDRESS, and reads its
whole mempool.`, or on Bitcoin Cash `…, and compares its whole mempool
with the node's.`

In wallet mode ([Wallet mode](wallet-mode.md)), the program prints these lines, beside
those of its node:

| Line | When |
|---|---|
| `Wallet mode follows only this account, and keeps the whole history of it: …`, with `Start the first sync with this account? [y/N]`, or `these N accounts` | The first start of wallet mode: the accounts, and what adding one later costs |
| `The folder DIR holds …. The node in DIR keeps SIZE of blocks. …`, with `Run the node of wallet mode in this folder? [y/N]` | A later start, on a folder of a node that holds the blocks of another, such as the node of a whole index. At the first start, the same two lines are part of the first question. Only an answer at the terminal says yes to either, not `--yes` |
| `--descriptors leaves out this account, which the index follows: …`, or `these N accounts` | A later start whose `--descriptors` leaves out accounts that the index follows: it goes on following them ([Adding an account](wallet-mode.md#adding-an-account)) |
| `The index follows this account: …`, `--descriptors adds this account: …`, with `Add this account? [y/N]`, or `these N accounts` | A later start names accounts that the index does not follow: [Adding an account](wallet-mode.md#adding-an-account) |
| `The indexer cannot ask whether to add these accounts and start the new first sync again: its standard input is not a terminal. It goes on with the accounts that it follows. …` | While a new first sync runs, a start that adds an account with a past, with no terminal and without `--new-sync` |
| `The indexer cannot ask whether to add these accounts: its standard input is not a terminal. It goes on with the accounts that it follows. …` | After that question, with no terminal and no `--yes` |
| `The option --yes says yes: the first sync starts.`, `The option --yes says yes: the new first sync starts.`, `The option --yes says yes: the accounts are added.` | `--yes` answered a question |
| `A new first sync reads the whole chain again, from its first block, for …`, with `Start a new first sync of this account? [y/N]`, or `these N accounts` | `--new-sync`: the accounts, and what the sync costs on the node |
| `Starting a new first sync of the wallet index in DIR.` | After a yes to that question |
| `Cannot start a new first sync in DIR: its drive has N MB free, and the start of the sync writes N MB there. Nothing was changed: free some room, then start the indexer again.` | The drive of the index lacks the room that the start of the sync writes: its frozen lines, keys and ids. It is checked before the first write |
| `Cannot start a new first sync in DIR: the drive is full. Nothing was changed, and the next start deletes what was written: …` | A write of the start failed all the same, as when another program filled the drive. The index before stays live |
| `The node of the indexer starts with -reindex: it deletes its blocks, and downloads the whole chain again.` | A new first sync, on the node that the indexer runs, until the node answers |
| `Deleted DIR, a folder of the wallet index that it no longer uses.` | A start after a stop in the middle of the start of a new first sync |
| `Opening the wallet index of N accounts in DIR.` | Each start, once the node answers |
| `Serving the wallet index on ADDRESS:PORT with N cores.` | The server listens |
| `It follows the node through its RPC at URL, its REST interface and its ZeroMQ notifications.` | The server listens |
| `The wallet index reads the node's chain, up to block HEIGHT.`, `The wallet index has read up to block HEIGHT of HEIGHT.` | The first sync, or a later start that the node passed: when the node's height is known, then every 30 seconds at most. Also while the node downloads the chain, every 30 seconds at most |
| `The node downloads the chain: the wallet index reads each block that the node gets, and has the node's chain once the download ends.` | The index is at the node's best block, but the node is in its first download, or has headers more than 3 blocks above the index, as at a first start on the node of the indexer: until the download ends |
| `The wallet index has the node's chain, up to block HEIGHT, and follows the node.` | The index has read the node's best block, and the node does not download the chain; at a first start, once the first sync has ended and the routes answer |
| `The node is behind the index (its height HEIGHT, the index's HEIGHT). The index waits for it.` | Before the index has the node's chain: the node's chain has less work than the index's up to its last fold, as after a reindex (the same line below). The second height is that of the newest block of the index |
| `The node has deleted its blocks below height HEIGHT, and the new first sync reads every block: start the node again with -reindex, which downloads them again. The index waits for it.` | A new first sync, on a node of `--node` with `prune=1` |
| `The node's REST and its RPC disagree. … The index stays where it is, and asks the node again after a pause.` | The node's REST interface gives at a height another block than its RPC names there, or its chain ends or turns below the RPC's best block, under the same best block twice in a row: a broken node, or a proxy between the indexer and the node. The index connects only the blocks that the RPC names, answers as it stands, and asks again every minute; `/health` warns meanwhile |
| `The node's RPC contradicts itself. … The index stays where it is, and asks the node again after a pause.` | The node's RPC names at the height of its best block another block than its best block, or no block at a height at or below it, under the same best block twice in a row: a broken node, or a proxy between the indexer and the node. The index answers as it stands, and asks again every minute; `/health` warns meanwhile |

Wallet mode ends with the exit code 1 (78 for the lines above) after
a line on its standard error that says why it does not start, and what to
do. Among them:

| Line | Why |
|---|---|
| `Nothing was started. The indexer starts the first sync after a yes.` | The answer to the first question was not a yes |
| `The indexer cannot ask whether to start the first sync of wallet mode: its standard input is not a terminal. …` | No terminal, and no `--yes` |
| `The indexer cannot ask whether to run its node in DIR, which holds …: its standard input is not a terminal. …` | No terminal, with or without `--yes`, on a folder of a node that holds the blocks of another: [The node of wallet mode](wallet-mode.md#the-node-of-wallet-mode) |
| `Wallet mode needs the accounts of the wallet at its first start: …` | `--wallet` with no `--descriptors` |
| `FILE is open to other users (mode MODE), and it holds the keys of the wallet: …` | The file of `--descriptors` is not its owner's only |
| `The folder DIR holds a whole index: wallet mode needs a folder of its own. Give another folder with --dir.` | `--wallet` on the folder of a whole index |
| `The indexer cannot stop the node that an earlier run started with its files in DIR, the process PID: WHY. Stop that process first.` | A start of wallet mode finds the node that an earlier run left running, and cannot send it SIGTERM, such as a process of another user |
| `The folder DIR holds a wallet index, which does not take …` | An option of the whole index, on the folder of a wallet index |
| `Nothing was changed. Start without --descriptors to go on with the accounts that the index follows.` | The answer to the question of added accounts was not a yes |
| `Nothing was changed. Start without --new-sync to go on with the index as it is.` | The answer to the question of a new first sync was not a yes |
| `The indexer cannot ask whether to start a new first sync: its standard input is not a terminal. …` | `--new-sync` with no terminal, and no `--yes` |
| `The first start of wallet mode reads the whole chain: --new-sync is for an index that has done so already. Start without it.` | `--new-sync` at the first start |
| `Wallet mode listens on 127.0.0.1 only, and --host is ADDRESS: …` | `--host` in wallet mode |
| `The drive of DIR has N GB free, and …` | The drive is too small for the first sync: [The node of wallet mode](wallet-mode.md#the-node-of-wallet-mode) |
| `The node started from a snapshot of the unspent outputs (loadtxoutset), and still validates the chain below the snapshot in the background: …` | A node of `--node` that has not validated its whole chain |
| `The node has deleted its blocks below height LOW, and the first sync of wallet mode reads every block: …` | The first start, on a node of `--node` with `prune=1` that has deleted blocks |
| `The node at URL follows the chain "NAME" (block 0: HASH), not the chain of --net NET, "NAME" (block 0: HASH). Give the indexer a node of NET (--node, --node-rpc), or give --net the network of that node.` | `--node-rpc` reaches a node of another network, such as a node of regtest for `--net btctest4` |
| `The node at URL follows the chain "NAME" (block 0: HASH), not the chain of --net NET, "NAME" (block 0: HASH).` | The node that the indexer runs follows another network, though the indexer starts it on the network of `--net` |

While it serves, wallet mode writes on its standard error the lines on
the node of the whole index, but for what it does about new blocks
meanwhile: it reads them through the node's RPC and REST interface, not
from the node's files. Where the whole index `follows the node's block
files every 5 seconds`, wallet mode `asks the node for its new blocks
every 5 seconds`, and while the RPC does not answer, it `follows no new
block`. It writes these lines too:

| Line | When |
|---|---|
| `The node is behind the index (its height HEIGHT, the index's HEIGHT). The index waits for it.` | The node's chain has less work than the index's up to its last fold. The index folds its blocks into its files 144 at a time, and keeps its newest 100 to 243 blocks apart (432 at a time and up to 531 while it is more than 4,032 blocks behind the node's best block): at the same difficulty, the node is then below the last folded block, 101 to 244 blocks or more below the newest block of the index, by the blocks that came since the last fold. This comes after a reindex, an `invalidateblock` of an older block, or a start of the node from an older copy of its folder. A node closer below is not waited for: the index undoes its blocks above the node's best block (the next line), and reads the node's blocks again as they come. While it waits, the routes answer from the index, without the mempool, and leave out a transaction of the node's mempool asked by its id, as one that they do not know. `hw sync` then shows the confirmed balance, and a pending transaction that spends an unconfirmed one as in conflict, until the node is level again. The second height is that of the newest block of the index |
| `N blocks left the index's chain, at heights FROM to TO: the node's best block is now HASH, at height HEIGHT.` | A step undid blocks of the index: at a reorganisation of the node, or when the node went below the newest block of the index, as after an `invalidateblock`. With one block: `1 block left the index's chain, at height TO: …`. The whole index writes `Blocks FIRST to LAST left the chain.` then |
| `The node of --node prunes on request (prune=1): the indexer deletes the node's blocks that the index has read and folded.` | Each start with a node of `--node` that has `prune=1`, and a restart of the node under a running program, with `prune=1`, after it kept its blocks |
| `The node holds more than 8000000000 bytes of blocks that the index has not read: the indexer turns the node's network off until it has read them.` | A node that the indexer prunes, its own or one of `--node` with `prune=1`, downloads blocks faster than the index reads them ([The node of wallet mode](wallet-mode.md#the-node-of-wallet-mode)) |
| `The index has read every block that the node has: the indexer turns the node's network on again.` | The index has read the blocks that the node holds, after the line above |
| `The indexer turned the node's network on again: it had turned it off before it stopped.` | A start after the indexer was killed while it held the node's network off |
| `The block at height H could not be read. WHY` | A block that the node's REST interface gave is not the block asked, or does not match its header, or the scanner refuses it, or the connection failed: the indexer reads it again a minute later |
| `The wallet index follows the node.` | The node is level with the index again, or its REST and RPC agree again |
| `The address ADDRESS is refused: the index read a block that paid it before it watched the address. A new first sync makes the index exact again: start the indexer again with --new-sync. …`, `The addresses ADDRESS, ADDRESS are refused: …`, `N addresses are refused, among them ADDRESS, ADDRESS, ADDRESS: …` | Once the index has the node's chain, at each start, and each time that more addresses are refused: their account was added with a past, or a payment was far past the window of its chain. The line names the addresses refused since the last, three at most. Its end says what the sync costs on each kind of node, as the warning of `/health` does |
| `The node's REST and its RPC disagree. … The index stays where it is, and asks the node again after a pause.` | The node's REST interface gives at a height another block than its RPC names there, or its chain ends or turns below the RPC's best block, under the same best block twice in a row: a broken node, or a proxy between the indexer and the node. The index connects only the blocks that the RPC names, answers as it stands, and asks again every minute; `/health` warns meanwhile |
| `The node's RPC contradicts itself. … The index stays where it is, and asks the node again after a pause.` | The node's RPC names at the height of its best block another block than its best block, or no block at a height at or below it, under the same best block twice in a row: a broken node, or a proxy between the indexer and the node. The index answers as it stands, and asks again every minute; `/health` warns meanwhile |
| `The node restarted, or another node answers in its place: the indexer checks its network and its kind again, as at a start.` | The node's uptime grew otherwise than the time since the last look; also after the computer slept. A node that a start refuses then stops wallet mode, with the line of the start. Else the indexer looks at the node every 5 seconds, until two looks in a row find the same best block: the notifications may come from another node than the one that answers |
| `The wallet index stopped. WHY` | The follower cannot go on; the server stops first. For a damaged file, the exit code is 78 (above) |
| `The wallet index stopped. The node's chain parts from the index's above height HEIGHT, below the folds that the index can undo. The index needs a new first sync: start the indexer again with --new-sync: …` | The node reorganised its chain deeper than the index can undo: [A new first sync](wallet-mode.md#a-new-first-sync). The end of the line says what the sync costs on this node. The program ends with the exit code 1, and each start after it stops with the same line until a new first sync |
| `The wallet index stopped. The node deleted the block at height H: WORDS. The index has not read it, and needs a new first sync: start the indexer again with --new-sync: …` | The node deleted a block that the index has not read yet, by a `pruneblockchain` of another program or by hand: the indexer deletes only blocks that the index has read. The program ends with the exit code 1 |
| `The wallet index stopped. The node has deleted its blocks below height LOW, but the index has read the blocks up to height HEIGHT only: …` | A later start, or a restart of the node under a running program, after the node deleted blocks that the index had not read. The program ends with the exit code 1 |
| `The wallet index stopped. The node has deleted its blocks below height LOW, and the first sync of wallet mode reads every block: …` | A first sync in a node folder that holds the node of another wallet index, such as the folder of `--node-data` of an index that you deleted. Once no index uses that folder, delete it and start again: the indexer makes a new node there. The program ends with the exit code 1 |
| `The wallet index stopped. A copy of this wallet index runs on the node in DIR: …` | A copy of the folder of the index started on a node of `--node` with `prune=1`, while the index runs on it: [The node of wallet mode](wallet-mode.md#the-node-of-wallet-mode). The program ends with the exit code 1 |
| `The wallet index stopped. Another wallet index runs on the node in DIR, or a copy of this one. …` | An index started on a node of `--node` with `prune=1` whose file `indexer-wallet` was deleted, while another index, or a copy, runs on it: [The node of wallet mode](wallet-mode.md#the-node-of-wallet-mode). The program ends with the exit code 1 |
| `The new first sync has read the node's whole chain, to height HEIGHT: it has ended.` | A new first sync has ended |
| `The new first sync has read the node's chain to height HEIGHT, below the height HEIGHT that the index before it had read: …` | A new first sync waits for the node's chain to reach the height of the index before it |
| `The new first sync has read the node's chain to height HEIGHT, and ends once it has read the node's best block, from a node that has every block of its headers, past its first download.` | A new first sync waits for the node's download |
| `The wallet index has read up to block HEIGHT of HEIGHT.` | A new first sync still waits for the reason that one of the two lines above said: every 30 seconds after it, as during the first sync, with the height of the node's best header |
