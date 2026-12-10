# The answers of wallet mode

What to know before work on the routes of wallet mode, the modules of
`Haskoin.Indexer.Wallet.Web`, or their specs. The design is in
`architecture.md`, "The answers of wallet mode"; the routes of the whole
index: `web.md`.

## The code

- The answers are the whole index's `Answers` record, filled from a
  wallet (`Wallet.Web.Answers`). What the mempool adds comes from the
  exports of `Haskoin.Indexer.Answers` ("The mempool over a chain"):
  call them, never copy them, or the bytes drift from the whole index.
- `Wallet.Web.Published` is what one question reads; the follower keeps
  its own value in `Readers` of `Wallet.Index`, and `walletSource` picks
  a `Published` in it. `Web.Answers` also exports a constructor
  `Published` of `Publication`: import it qualified, as `Wallet.Web.Answers`
  does (`Publication.Published`).
- `hw` asks ids after `POST /transactions` (`listedWithin`) and, at each
  sync, the parents of its pending transactions (`recordStanding`): a
  refusal fails `hw sync`. An id that the node took (`Wallet.Web.Handed`)
  or the mempool of a node behind holds (`heldBack`) is left out: `leftOut`.
- `hw` judges `/health` by `storeRefusal` of haskoin-wallet's `Store.hs`:
  a report not `ok` gives its reasons (blocks behind, no peer, old
  block); "still loading" only shows for an `ok` report whose mempool is
  `syncing`. The report of wallet mode: `Web.Health.beforeFollowing`.
- During a first sync (file `first-sync` of the generation) or a new
  one (`carried-ids`), `checkSync` of `Web.Answers` refuses by
  `Refusals.syncRefusal`, and `walletHealth` fails, both from
  `Published.syncSentence`. A new refused route goes through `synced`.
- A spec that updates `stage` of a `Follower` and imports `SyncRun (..)`
  gets an ambiguous field: import `SyncRun (SyncRun)`, build it in order.
- A test that a question holds its files must make the follower commit
  (a fold) while the question runs: with no commit, a source that only
  peeks answers alike ("a question while the follower goes on").
- A transaction that spends an output of a watched address is a wallet
  transaction, not a spender record. A spender record spends an output
  of a wallet transaction and is not one: a test of one needs three
  blocks (pay w0, spend w0, spend that).

## The specs

- The routes of one address are `/address/A/transactions` only: a
  balance is `/address/balances?addresses=A`, the unspent outputs
  `/address/unspent?addresses=A` (`Web/Routes.hs`). Another path
  answers an error, which a spec reads as no answer.
- `Wallet/WebSpec` compares every route with the whole index, byte for
  byte, and `Wallet/RefusalsSpec` pins each refusal. A wallet at a chosen
  state: `followedWhere` of `test/.../Wallet/Followed.hs`, with a
  condition on the height and the wallet; the whole index at the same
  height: `withIndexAt` of `RegtestIndex`.
- "Before a fold": the tip layer holds `keep + foldSize - 1` blocks (21
  with 10 and 12). A mempool of the next transactions of the chain:
  `fromChainOf` with `mempoolOn`; one made in a test: `pooledTx`.
- Check that a state with a mempool tests it: drop the mempool from the
  balances and see the spec fail. Before a fold, the transactions of the
  next two blocks changed no balance; the next 8 transactions of the
  chain do (`nextTxs`). No spender record of the regtest chains has a
  spent output.
- A spec builds `Published` with `syncing = Nothing` and `Serving` with
  `nodeFacts = pure Nothing`; a sync: `servedDuringSync` of `RefusalsSpec`.
- Made blocks (`MadeChain`) are dated 1,700,000,000 + 1,000 × height:
  block 14 is at 1,700,014,000.
- A key forced by hand (`forcedChain`, `withForced` of `RefusalsSpec`)
  reaches the window only: the mempool layer and `keyOf` of an address
  asked use true keys. So the filter of the mempool by script is tested
  on `walletPool` itself; a pool that mixes the wallet's script and a
  stranger's cannot be made, and its `txs` filter has no test.
