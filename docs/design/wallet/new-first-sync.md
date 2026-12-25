# A new first sync

**The problem.** Three troubles of a wallet index have one way out, a
read of the whole chain again from its first block, with every address
watched whose past the index needs: a fork below the blocks that the
index can undo, which stops the follower; a node of the user's that
deleted blocks that the index had not read, which stops it too; and an
address that a block paid before it entered the window, which the index
refuses for good, since it does not read a folded block again. An
account with transactions, added to an index, needs the same read. The
sync runs in the folder of the index, with its one node: the index stops
answering for the time of the sync ("Rejected" below says why).

**The switch.** `--new-sync`, or a request of a program that embeds
the indexer ("The request" below), at a later start, asks its
question (`Wallet.Mode.Question.newSyncQuestion`: the accounts, what the
sync costs on this kind of node, and that `hw` cannot sync until it
ends), then, before the node starts:

1. `Wallet.NewSync.newGeneration` writes the folder of the next
   generation, `wallet-N+1`, beside the live `wallet-N`, which no
   reader opens meanwhile. Its module header says what the new
   generation keeps of the old: where each chain starts, the seen set
   (linked), the ids that a client may hold (carried), and the lines of
   the blocks that the old one read (frozen).
2. The file of the accounts goes into it, of mode 0600 from its
   temporary file on (`Sediment.Drive.writePrivately`).
3. A rewrite of the mode file names it live, with `reindex wanted` on
   the node that the indexer runs, and with the id of the request that
   the start takes, if any: that write is the commit.
4. The old generation is deleted. Each start deletes the generation
   folders that the mode file does not name
   (`Wallet.Mode.Folder.removeUnnamed`), so a stop at any step leaves
   one generation, whole: the old one before the commit, the new one
   after.

Before its first write, step 1 asks the drive for the room that it
writes (`NewSync.startBytes`): the frozen lines, which are the largest
part (the lines of `blocks.dat`), the keys of each chain from index 0 to
the end of its window, the ids, and 1 MiB for the small files. A drive
with less refuses the start, with nothing written. Once the old
generation is deleted, the new store grows back to the size of the old
one, so the sync needs no more room at its peak than the start wrote,
besides the blocks that the chain gains meanwhile and the key sets of
its tip layer, up to 531 blocks while it is far behind its node ("The
key sets on the drive"). A write that fails all the same, as when
another program fills the drive, ends the program with a sentence that
names the folder (`NewSync.startFailed`), before the commit: the old
generation stays live.

The switch runs at the start only, where the tip layer and the mempool
are empty, so the start of each chain comes from the seen set alone: an
address whose only use was in a block that the old generation had not
folded, or in its mempool, may enter the window late, during the sync.
It is then refused, as any address whose key the seen set holds when it
enters; never answered without its past (`Wallet.NewSyncSpec`).

**The request.** A program that embeds the indexer asks for a new first
sync at one moment (`hw resyncindexer`), and the next start begins it
(`Embedded.requestNewSync`). The sync is durable only at the commit, so
a request that the caller kept itself, and dropped as the start began,
was lost at every failure before it: a folder that a run which had not
stopped yet still held, the room of step 1, a write that failed, a
signal, a loss of power. The service then started again on the old
index, and its refused addresses stayed refused. The index keeps the
request instead (`Wallet.Mode.Request`):

- `requestNewSync` writes the file `new-sync-request` of the folder of
  the index: one line, the id of the request, the 32 hex digits of 16
  random bytes, new at each call, under another name, synced, then
  renamed. It takes no lock, so that the caller writes it while a run
  holds the folder, then restarts the run.
- The mode file keeps the id of the last request that the index took,
  in its field `request`, and the commit writes it.
- A start reads the file once, after the lock of the folder. The request
  is pending when the file is there and its id differs from the one of
  the mode file (`pendingRequest`, pure). A pending request makes the
  start a new first sync, as `--new-sync` does, and the log says that it
  was requested.

So every failure before the commit leaves the old id in the mode file,
and the next start finds the request pending again; every start after
the commit finds the ids equal, and begins nothing. Two requests before
a start are one sync: the second id replaces the first. A request made
during a run waits for the next start, since the run read the file at
its start only. A request made while a new first sync runs has a new id,
and the next start begins another, with every account, as an added
account with a past does. A file that cannot be read, or does not hold
one id, fails the start with a sentence that names it: taken for no
request, it would lose one. A first start that finds a request file
(stray: `requestNewSync` refuses a folder with no wallet index) writes
its id in the first mode file, so that it never becomes pending.

Rejected: the deletion of a request once the mode file holds its id, as
a start's clean-up. The request takes no lock, so a start that deleted
the file could delete a request written between its read and its
deletion, unseen: the fault that the file is for. The file stays, a few
bytes, until the next request replaces it or the index is deleted. A
request under the lock of the folder: it would fail while the run that
the caller is about to restart holds the folder. A mark that the caller
deletes once the sync is durable: only the indexer knows that moment.

**`-reindex`, once.** The node that the indexer runs has deleted the
blocks, and gives them again only with `-reindex`, which downloads them.
Bitcoin Core and Bitcoin Cash Node start the download over at each
`-reindex`, so the program gives it while the mode file says `reindex
wanted` only: at each start of the node, its starts after an end of its
own included (`Managed.Node.withWalletNode` asks for the arguments at
each start). Once the node answers, the field says `started`, and no
start gives the option again; a stop between the start of the node and
that write gives it once more, before any download that counts. The
indexer never restarts a node of the user's: on one with `prune=1`,
which lacks the first blocks, the follower waits, with the stage
`BlocksGone` in the log and in `/health`, and prunes nothing, until the
user starts that node again with `-reindex`. A node of the user's that
keeps its blocks gives them again through REST.

**The frozen lines.** The seen set of the new generation starts with
every key of the old one, linked. A fold adds the keys of a block to it
only when the block differs from the line that the old generation had
at its height (`frozen.dat`): the same block would add each key a second
time, and a block that a reorganisation brought pays keys that the set
lacks. The file goes once the folds pass its last line, and a fold
reads only the lines of its blocks.

**The carried ids.** A client may hold the id of a transaction that the
old generation answered. Until the sync has read the chain again to the
height that the old one had folded, such an id is neither in a record
nor named gone: a block that the sync has not read yet may hold it, and
an answer of gone would make `hw` drop a payment. The file
`carried-ids` keeps them apart from the recent ids; the open of the
store takes them out of the recent ids, where a stop in the middle of
the end leaves them. The recent ids of the sync itself stay in memory
until its end ([wallet-index.md](wallet-index.md), "The recent ids
during a sync"). The file is written also with no id, after an old
generation that answered no transaction: it marks the sync until its
end, which the mode file marks only for the node that the indexer runs.

**The end.** `Wallet.Follow.Course.newSyncEnd` decides it, pure: the
index at the node's best block, at or above the height that the old
generation had folded; the node with every block of its headers, past
its first download; and the node's whole mempool read, where a carried
id may be. The follower looks after each wake and after each read of
the whole mempool, since on a quiet chain no wake follows that read.
Then the carried ids join the recent ids, those that nothing holds are
named gone as after any start, the mode file loses its field `reindex`,
and the log says that the sync has ended. A stop between the first
write and the last leaves a sync that the next start ends. A node whose
chain stays shorter than the old height keeps the sync waiting: the log
says why when the reason changes, and `/health` warns. While it waits,
the log says how far the index has read every 30 seconds, the pace of
the first sync (`Course.syncWaitLine`): on the node of the indexer, which
downloads the chain again, every block wakes the follower, and a line
for each would make some 900,000 lines on mainnet.

**Rejected.** A new index of every account in another folder, the way
out before this one: the user moves the index, the node of the indexer
downloads the chain into a new folder anyway, and the new index has
neither the seen set nor the ids that `hw` holds. A new first sync in
the background, beside the index that answers, with a switch to the new
generation at its end: it would keep the answers of every account for
the time of the sync, hours to days on mainnet, but the sync is rare (a
fork deeper than the journal, blocks that a node of the user's deleted,
an account with a past). Its cost is lasting: a second node that the
indexer pilots beside the first (its start, its watch, its pruning, its
stop, its ports and its folder; a node of the user's with `prune=1`
serves one index only), two indexes on the drive at once, and a switch
that a crash may stop at each point, each with its recovery. A user who
needs answers during the sync runs a second indexer by hand, in another
folder, and points `hw` at it once it has synced (`docs/wallet-mode.md`, "Answers
during a new first sync"). A check of the room before the switch: the
new generation starts with links and empty files, and the old one is
deleted before the node starts, so the drive holds at most the old index
and a few small files.

**Tried.** On regtest, with the node that the indexer runs and a chain of
3,110 blocks (2 GB) that a second node gave it, the sync survived a kill
of the program during the download (the node had `-reindex` once), and a
kill of the node 10 s after its start (the program started it again
without `-reindex`; the follower took it for restarted and checked it
again; the sync ended at the node's best block with the answers of
before for 360 addresses, none refused). On a node of the user's with
`prune=1`, the follower waited with `BlocksGone`, pruned nothing and
left the network on, then ended once the node started again with
`-reindex`. A reorganisation of 400 blocks under a journal of 288
stopped the follower, and the sync gave the answers of a whole index
again. `hw` saw the same wallet after the sync, on Bitcoin Core with
`--node`, on a pruned node of its own, and on Bitcoin Cash Node.

## Adding an account

**The problem.** An account that a later start names is new to every
layer of the index: the window has no chain of it, and the store none of
its history. Its past in the blocks that the index folded is lost, since
the index keeps no block and its node deletes them. Its past in the tip
layer is not: a start reads the blocks above the store again. Only the
seen set tells which: it holds the key of every address that a folded
block paid, those of the new account among them.

**The question.** Before it, and before the node starts,
`Wallet.Added.addedPast` derives the first window of each chain of each
added account, the 100,000 keys of the lookahead, and looks for them in
the seen set of the live generation. The question
(`Wallet.Mode.Question.addQuestion`) says of each account whether the
index lacks none of its history, and answers it whole, or refuses the
addresses that the folded blocks paid until a new first sync; and then
that `hw` cannot sync a portfolio that holds such an account, since the
refusal of one of its addresses fails the sync of the portfolio, while
the accounts already followed answer as before. Without a terminal and
without `--yes`, the log keeps the question and the start goes on
without the accounts: a program that a service starts again with the
same options must not stop for good on a question.

**The add.** A yes writes the file of the accounts again, the added ones
after the others (`Wallet.Kept.writeKept`, of mode 0600 from its
temporary file on): that write is the commit. `openWallet` then takes
the chains of the file: those that the file `window` names come first,
and the others are added. Their first window is derived from index 0,
as bytes, and `Wallet.Window.addChains` puts them in the table at once,
with no use. A key that a watched address with the same script had has
joined, and enters as those of a growth do (`enterKeys`). The other
keys are new: the open looks for them in the seen set as the bytes of
their chains (`Wallet.Seen.Snapshot.seenAmongBytes`), and a new key that
the seen set holds is unknown, and its address refused. No value of the
heap is made for a key, but for the few that the seen set holds
("Measured", the add). The open writes the unknown keys, the keys of
the new chains, then the window. A stop before the window leaves the
files of the old one, and the next open adds the chains again, to the
same files (`Wallet.AddedSpec`).

**During a new first sync.** The seen set of a new first sync is the one
of the generation before, linked ("A new first sync"), with the keys of
the blocks that the sync read since. A key of an added account that it
holds may come from a block that the sync has read without the account,
whose past is lost for this sync, or from a block that only the
generation before had read, which the sync will read again: the seen
set keeps no height, and cannot tell. Added in place, the account would
be refused at the open, and no read of the sync lifts a refusal: the
user would wait for the whole sync, then need another. So an added
account with a past starts the sync again from its first block, with
every account: the question says so, with what a new first sync costs
on this node (`Question.addSyncRunning`), and a yes writes the next
generation from the live one, as `--new-sync` does. Only the user at the
terminal answers it: `--yes` alone never starts a new first sync, and
`--yes` with `--new-sync` does. An added account without a past is added
in place, since no block that the index read paid it, and the sync
reads the others with it (`Wallet.NewSyncSpec`). A start again costs
the blocks that the sync had read: on a node of the user's that keeps
its blocks, a read of them again; on the node that the indexer runs,
which deletes them, `reindex wanted` again, and the node downloads the
chain again from its first block; on a node of the user's with
`prune=1`, the index waits for the user's `-reindex` once the node lacks
the first block. Rejected: the height of the add kept, with the blocks
below it read again for the account alone. It needs the height at which
each key was paid, which the seen set does not keep, or a second seen
set of the sync's own reads, and the blocks below that height, which the
node that the indexer runs has deleted: more state, and the same
download on that node.

**Rejected.** A refusal of every account that the index does not
follow, the way before: a new index of every account in another folder,
which reads the whole chain again even for an account never used. A
read of the folded blocks again for the added account alone: the node
that the indexer runs has deleted them, and on a node of the user's it
is the read of a new first sync, for one account. A question that stops
a start with no terminal, as the first one does: the index answers
nothing then, also for the accounts that it follows.
