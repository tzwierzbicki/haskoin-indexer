# The follower of wallet mode

What to know before work on the follower of wallet mode
(`Haskoin.Indexer.Wallet.Follow` and its modules `.Chain`, `.Steps`,
`.SeenMerges`, `.Course`, `.Pool`, `.TipTxids`, `.Web`), its specs, or a
trial of it against a node. The wallet index under it: `wallet-store.md`.
The routes over it: `wallet-web.md`. The node, REST and pruning:
`wallet.md`, `wallet-rest.md`. The design: architecture.md, "The
follower of wallet mode".

## The specs

- Drive a follower with `test/Haskoin/Indexer/Wallet/Follow/FollowerRun.hs`
  (`followerIn`, `follows`, `undoes`, `madeSource`; a node's outputs and
  mempool entries: `coinsOf`, `entriesOf`): made blocks, with no process.
  Its state is `Steps.currentState`, the last state given to the readers.
- What a reader sees: `answered` in `Follow/StopsSpec.hs` (the
  addresses' transactions from `Wallet.View`, the mempool's from
  `Layers.Mempool.addressPool`). Check a rule of the answers there, not
  on the recent ids: a check that took a recent id as known passed with
  `noteExits` doing nothing.
- `Wallet.MadeChain` exports a `Coin` that clashes with the one of
  `Layers.Mempool`: import `MadeChain hiding (Coin)`.
- `withReader` works inside a `Point` hook: the hook runs between the
  writes of a step, never inside a give.
- A rule of a start holds for a whole list (`Steps.replaceStep`, Bitcoin
  Core) and a comparison (`Steps.mendStep`, Bitcoin Cash Node): StopsSpec
  plays both. Tip ids that left the chain during a stop reach the left ids
  through `Steps.unheard`: moments (AfterStep 3, 1) and (10, 1) need it.
- Merges in a spec: `follows` is a range of one block, whose merges run in
  line; `readsTo`/`readsUpTo` give steps to the worker, in a fixed order
  (`scheduled`; `Held` keeps a whole file uncommitted while blocks connect).
  Only `mergingSettings` on `mergingChain` reaches merges of several steps.
- A step refused: empty the files that the seen set names at `BeforeWrite`,
  or, in line, at the `Committed` before it, and give their bytes back
  after (`refusedRun`, `MergeSpec`). `pileBound = 0` still gives steps to
  the worker: the pile leaves out the inputs of a flush, and is then 0.
- The routes over a follower: `Follow/WebSpec.hs` serves
  `followerSource` and, at each step, `fixedWalletSource` on the same
  state (`WebCalls.serveSource`). Dropping the mempool in the join must
  fail it. To ask the routes' record itself: `Web.Answers.withAnswers`.
- `Chain.catchUp` asks the node's RPC, which no spec helper plays: put
  a rule of it in a pure function of `Course`, and check it on a wallet
  of `FollowerRun` (`behindStage` in `CourseSpec`: after blocks 0 to 5,
  blocks 0 to 2 are folded and 3 to 5 in the tip layer).
- A node behind in a spec: give the stage `NodeBehind`, a mempool with a
  transaction of a folded block, and `heldIds` (`Follow/WebSpec.hs`,
  `behindRun`): the follower of the node keeps out one of the tip layer
  (`Keeper.tipHoldsTx`), which `takeEntries` alone does not.

## Trials against a node

- A ledger of a Bitcoin Cash chain, computed apart to compare with, takes
  a block in two passes, its outputs then its spends: Bitcoin Cash Node
  orders a block's transactions by id, so a spend may come before its
  parent in one block. A ledger in one pass shows a false mismatch.
- Count calls in the node's `debug.log` (a loop of wakes shows only there):
  `-debug=rpc` logs `ThreadRPCServer method=NAME user=…` (Bitcoin Cash
  Node: no ` user=`), so match up to a space or the end; REST, under
  `-debug=http`, `request for /rest/` (the trial's `rpcCalls`).
- A start names the left ids with its first mempool step, after the
  chain. To check left ids after a restart, wait for the line "The
  indexer has the node's mempool": with an empty mempool, "at the best
  block with the node's mempool" holds before that step.
- A program that reads `getRTSStats` needs `+RTS -T`, or it dies at the
  first read, after a first sync that may have taken half an hour.
- While the node is behind, Bitcoin Core's mempool message waits behind
  its block messages (1 s each), Bitcoin Cash Node is compared only at
  the index's best block, and a start reads no mempool: the layer misses
  new transactions, which `Chain.listHeld` lists (`Steps.heldIds`).
- After a failure that may mend, such as a stopped node, the follower
  pauses 60 s (`retrySeconds`): a trial that stops and starts the node
  sees the next block up to a minute later (48 to 53 s on regtest).
- A node with less chain work is behind only below the last fold
  (`Course.isBehind`): above it the follower undoes the blocks as a
  reorganisation. A copy of a regtest index without its node folder
  gets a new chain, and drops its unfolded blocks: balance 0, no wait.
- A reorganisation made on regtest with `invalidateblock`, then mined
  blocks, shows the follower the node below the index first: the line
  `N blocks left the index's chain` names that lower best block.
- On regtest, a peer behind a proxy (`addnode=` under `[regtest]` in
  `DIR/node/bitcoin.conf`, before the first start) shows the log of the
  node's download at 20 kB/s, or holds a first sync half way when it stops
  passing bytes. A peer found after the first look ends that at once.

## Traps

- A rule that needs the node's whole mempool, as the end of a new first
  sync: the first wake can come before the whole read, and on a quiet
  chain no wake comes after it. Run it from the keeper's `replaceMempool`
  and `mendMempool` too, as `Follow.endNewSync` runs (`keeperOf`).
- `Follow.Chain` connects a REST block only when the RPC's `getblockhash`
  names it (`Follow.Statement`): a trial that serves REST from another
  source than the node's RPC ends in the stage `NodeDisagrees`.
- The follower takes the node's kind from the node at each start and
  restart (`Course.nodeAtStart`): a node of the user's changed to `prune=1`
  between two starts is pruned with no question, with the line of
  `Course.pruneNotice`. Who runs the node: `Follow.Node.nodeRunBy`.
- With the hints way (Bitcoin Cash Node), a node behind makes every wake
  return at once (the pending list's block is never the index's best):
  a wait in `followLoop` (`behindSeconds`) holds it back; a loop of the
  follower that waits on a wake needs one too.
- A fold or an undo that the wallet index refuses committed nothing:
  `Chain.committing` retries it; its exception ends the follower. A
  refused step of a merge is no halt (`SeenMerges.refuse`). Commit a step
  on `currentState`, never on the wallet it was written from.
- A stop that a spec throws from the worker must be asynchronous
  (`GateStop`): `committing` takes a synchronous one for a failed write.
- A check of the node at a start goes in `Follow.checkNode`, which also
  runs after a restart of the node (`Chain.Restarted`, `checkedAgain`)
  in place: leaving `withNodeTiming` for it left `/health` with 0 peers.
- What `/health` says comes from the stage and `nodeHeight` of the
  given state, not from `Env.stageOf`: a change of either must be given
  (`Chain.setStage`, `settled`), or a first sync reads as finished or
  as still running.
- The mempool layer indexes addresses by key alone, and is the whole
  index's: a rule of the pool that decides what the wallet keeps reads
  the scripts itself (`Pool.outputScripts`, the member's `coins`) and
  asks `Window.isWatchedScript`. A collision needs `forcedChain`, or a
  `ChainStart` whose `scripts` differ from its keys (`PoolSpec`).
