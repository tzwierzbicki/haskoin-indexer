# The program in wallet mode

The program `haskoin-indexer` runs both modes, with one path for what
they share (`Haskoin.Indexer.Run`): the locks of the folders and the
node that it runs up to its start, with the program found or
downloaded, the question of `Managed.Choice` and the room on the drive
(`Run.Node`); the server and its stop (`Run.Serve`). `Run` reads the
mode of the folder (`Wallet.Mode.Start`), `Run.Whole` builds and follows
the whole index, and `Run.Wallet` runs wallet mode.

**The program and the run.** The run is in the library, and the program
(`app/`) is its terminal: it makes the settings of the run
(`Run.Settings`) from its options and from the folders of the home
folder (`~/.haskoin-indexer`, `~/.bitcoin`), writes the lines of the run
on its standard output and error (`Run.Caller.Tell`, given by `Lines`),
answers its questions at the terminal (`Run.Caller.Questions`), and ends
with the code 1 when the run throws its failure (`Run.Failure`), or 78
for an index that must be built again. So a
program that embeds the indexer, as hw, runs the same code with its own
folders, its own log and no terminal: the run never asks the system for
the home folder, never writes on a standard output, never reads the
standard input but for `--descriptors -`, and never ends the process.
The failures that such a program may word itself are typed, with their
data (the port, the folder, the room of a drive); the others carry the
sentence of the program. The words that tell the user how to start a
new first sync are a setting (`advice`), which every sentence that
names the remedy takes: the program gives `start the indexer again with
--new-sync`. The user of such a program cannot give the other options of
the program either, so the caller also says who reads the lines
(`Tell.audience`, of type `Audience`): the program's user, whose
sentences stay word for word, or the user of an embedding, whose
sentences say the same facts with no option of the program, and a remedy
in other words where there is one ("give the indexer the bitcoind of
Bitcoin Core", "Free some room on that drive"). The failures take it in
`describeFailure`; a sentence made deep in the node's code takes it from
the settings of the node (`NodeSettings.audience`) or from who runs it
(`RunBy`, which the RPC of the node carries: `RunByIndexer audience` for
the node of the indexer). Who runs the node also decides the remedy for
the program's user: a node of the user's takes `--node-rpc` or
`--node`, and the node that the indexer runs takes `--bitcoind` or
nothing, since the indexer reads its cookie and chose its network. These
words are the indexer's,
not the caller's: what the user of hw can do about a folder or a program
is hw's affair, and hw has the data of each failure to word its own.
The sentences of a node of the user's, of the whole index and of the
refusal of an option are the program's only: an embedding never reaches
them. Rejected: a copy of the run for the embedded case, which would
drift from the program that the specs run; and a setting for each
remedy, which would make the caller word sentences of the indexer that
it never shows.

**The interface of a program that embeds the indexer.**
`Haskoin.Indexer.Embedded` is the one module that such a program imports
([Using the indexer as a library](../../library.md)). It makes the
settings of a run of wallet mode with a node of its own, answers no
question (`canAsk` false, `yes` true), and turns the exception of a
failure into a returned `Failure`. Two entries of `Run` serve it, beside
the program's `runIndexer`: `setUpWalletIndex`, the first start of a
wallet index up to the writes of `settle`, which starts no node and
takes no port, and `runWalletIndex`, a later start only. A third call,
`requestNewSync`, writes a request of a new first sync in the folder,
with no lock, which the next start takes ("A new first sync", "The
request"). Each entry of `Run` gives the
process back what the run took, since the caller goes on after it: the
locks of the folders, kept in the `Locks` of the run and released at its
end; the handlers of SIGINT and SIGTERM that the process had, which
`catchSignals` returns; the mask of files, which wallet mode sets to 077;
and the count of capabilities, which a run sets to its cores. The
program keeps them until its process ends, as before. Each is given back
on every way out, an asynchronous exception included: the lock of a
folder is kept in the step that takes it, under a mask; the handlers are
installed under a mask, and the run's own code runs masked, with the
mode in `restore`. GHC's runtime installs its handler of SIGINT as one
that the system resets as it runs it (a second Ctrl-C ends the
process); `installHandler` tells it as a handler of every signal, so
`catchSignals` asks the system (`sigaction`, in C) and puts it back as
`CatchOnce`. The stop of a signal before the server is a throw to the
run's thread; while a failed run stops its node with exceptions masked,
that throw waits, and would land after the run in the place of its
failure. So the end of the run disarms it, or waits for it and takes it
(`Interrupt` of `Run`): the caller gets the failure. These calls change
what the whole process shares, and a process makes one at a time.
Rejected: a refusal of a second call at once, by a flag of the process:
it would also refuse a second run on the folder of a running one, which
the lock refuses with the reason that a caller words. A third entry,
`Run.Delete`, deletes a wallet index and its node folder under the locks
of a run, after it has stopped a node that a killed run left there
([Deleting a wallet index](../README.md#deleting-a-wallet-index)); it
changes nothing that the process shares. The accounts come
from the caller as descriptors (`FromCaller`), which the run merges into
accounts as it merges the lines of a file (`givenAccounts`). Rejected:
the mode of each file given at its write, in the place of the mask: it
would change every writer of the index for one caller, and the mask is
put back at the return anyway.

**The port before the node.** Both modes bind the socket of the server
before the node starts, and before the build with a node of the user's
(`withPort` of `Run.Serve`), with `SO_REUSEADDR` as Warp binds, and
listen only when the server runs (`Warp.runSettingsSocket`). A port
where a server listens fails the start in a second, where it failed
once the node had started: minutes, then minutes more for the node's
stop. Until the server runs, a client is refused at once, not left
waiting for hours in a queue of a socket that listens. On Linux, a
second socket binds a port where another is bound but does not listen,
when both set `SO_REUSEADDR`: two runs that start on one port both bind,
and the later to listen fails there, as before; the specs that run
programs side by side on the default port stay apart.

**The options.** `--wallet` asks for wallet mode at the first start of
an index, with the accounts in the file of `--descriptors FILE`, or on
the standard input with `--descriptors -`; `--fingerprint-bits` gives the
width of the seen set, 64 bits by default; `--yes` answers the questions
of wallet mode for a program with no terminal, but one: the question of
a node folder that holds the blocks of another, such as the node of a
whole index, is answered at a terminal only, since its yes lets the node
of wallet mode delete blocks that took days to download, and an option
given for the other questions of a service must not give it by the way
(`asking` of `Wallet.Mode.Question`, `nodeQuestion` of `Run.Wallet`);
`--new-sync`, at a later start, reads the chain again ("A new first
sync"). A later start needs none of them: the index keeps its mode in
`wallet` and its accounts in the file `descriptors` of its generation.
An option of wallet mode without `--wallet`, in a folder that holds no
wallet index, is refused: the mode is chosen once, at the
first start, and a start that forgot `--wallet` must not build a whole
index and download an unpruned chain. Wallet mode listens on 127.0.0.1
only, and refuses another `--host`: its answers are those of one wallet.

**The order of a first start.** The lock, then the marker of a deletion
that stopped before its end (the file `deleting`), which refuses the
start, then the mode file, then the
accounts, read and checked, then the test of hard links. Then what the
node is: with `--node`, its `getblockchaininfo` and its REST, and the
refusals of `Wallet.Node.Kind`, before any question; with the node of the
indexer, what its folder holds (`checkNodeFolder`). Then the question
before the first sync, then the question of `Managed.Choice` and of a
download, then the room on the drive (`Managed.Room.walletShortOf`, or
`walletIndexShortOf` beside a node of the user's, which needs the room of
the wallet index only; that room counts the key sets of the tip layer at
their widest, "The key sets on the drive"). Only then does the program
write the file of the accounts, the id of the index and the mode file, and
start the node. A start that a question, a refusal or the room stopped
leaves no wallet index, and the folder still takes either mode. Rejected:
the mode file at the yes of the first question, which a no to the question
of the node would have left behind.

**Why the index keeps its accounts.** The window grows from the keys of
its chains, and only the extended public keys derive the next ones, so
the index needs them at every start, after the user has deleted the
input. `Wallet.Kept` writes them in the form of the input, one descriptor
a line with its checksum, in a file of mode 0600 in a folder of mode
0700, as `hw` keeps `~/.hw`, and reads them back through the reader of
the input, whose checks they pass again. The files of the window name
each chain by its type, its branch and 8 bytes of the SHA-256 of its key
(`Wallet.Account.chainLabel`): they name no key, and a file of accounts
that derives other keys is refused by `openWallet`, never followed with
the keys of other chains. A later start that gives `--descriptors` again
goes on when they are the accounts kept, compared by their keys; a new
one is added after a question ("Adding an account"); one kept that it
leaves out stays, and the start says so (`Wallet.Kept.leftOut`): no
account is removed. One left in costs little and tells the node
nothing, since the index reads whole blocks; a new index of the others,
in another folder, drops it.

**The run.** The program opens the wallet index of the generation of the
mode file on `--cores` capabilities, 4 by default (below), then serves
at once: during a first sync, `/health` says how far it is, and the
routes refuse the questions about addresses and transactions until it
has ended ("During a sync"). The follower of wallet mode
(`followWallet`) runs beside the server, as the follower of the whole
index does. The follower writes no line of its progress, so the program
reads its state through the readers, every half second: on the standard
output, a line when the node's height is known, then one every 30
seconds at most while the index reads, and one when it has the node's
chain; then, in the log, a line at each change of the stage, such as a
node that falls behind the index and catches up again.

**The stop.** On SIGINT or SIGTERM, or when the follower ends on a
failure that lasts, the server stops first, as for the whole index
(`Run.Serve`). The follower is then told to stop, through a variable of STM,
and waited for, not cancelled: it ends where it is, turns the node's
network on again if it turned it off, and closes its connections to the
node's REST. Then the files of the index are closed, after the last
answer, then the connection of the routes to the node's REST, and the
node stops last. Bitcoin Cash Node waits up to 30 seconds for an open
connection before it stops, so none is left open. A stop by a signal
ends with the code 0, a failure with the code 1, or 78 for a damaged
file, as in the whole index.

**Tried.** On 2026-12-09, `hw` 0.10.0 ran against wallet mode on the
regtest chains of Bitcoin Core, with `--node` and with a pruned node,
and of Bitcoin Cash Node: a payment in and out, a sending through the
indexer, a stop and a start in the middle, a reorganisation, a
replacement on Bitcoin and a coin with tokens on Bitcoin Cash. `hw`
showed the balance, the transactions and the coins that it showed
through haskoin-store, and wallet mode gave the answers of the whole
index. On testnet4, from an empty folder, with the release build, for
the two accounts of a test wallet:

| | `--node`, a node that keeps its blocks | The node of the indexer, pruned |
|---|---|---|
| First sync | to height 165,569 in 171 s | to height 165,570 in 315 s, while the node downloaded the chain from a node of the same machine |
| Peak resident memory | 223 MB | 220 MB, and 2,587 MB for the node |
| On the drive | 71 MB | 73 MB, and 3.1 GB for the node |

For 100,000 addresses of each chain of the two accounts, 400,000 in
all, the balance of each, and the transactions and the unspent outputs
of each address that has a transaction, were those of the whole index
at the same block. A start of the first index, which had its chain,
followed the node 0.7 s after.
