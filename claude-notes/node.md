# The node and the mempool

What to know before work on `Node.Rpc`, `Node.Zmq`, `Node.Sequence`,
`Layers.Mempool`, `Layers.Outputs`, `Follow.Node`, `/health`,
`POST /transactions`, the options of the program, or a run against a
node. The design and the measures are in `docs/design/mempool-and-node.md`, "The mempool
and the node"; what the node sends in each case is in
`test/data/sequence/README.md`.

## Tests

- Unconfirmed transactions on outputs of the regtest chain: `MempoolTxs`,
  made by `python3 -B test/data/mempool/make_txs.py`; `fan` and its four
  descendants have a child that spends a sibling. `fromChain` gives a
  confirmed transaction as a mempool member. A follower with a mempool:
  `changeMempool follower (const (mempoolOf pool))` (`FollowSpec`).
- The order of the changes is tested on `Follow.Node.applyChanges`
  (`Follow/NodeSpec`), with no node; a whole mempool read on `loadMempool`;
  the wakes of `withNodeTiming` beside `RpcNode` (`LoopSpec`, `NodeSpec.beside`).
- The command line: `readLine` of the test module `CommandLine` reads it
  as the program does. `Options` has no `Show`: compare its fields.
  `--check-database` ends in `Main` before the node choice, through
  `CheckDatabase.checkDatabase` (`verifyNamed`); its lines are `reportOf`.
- Bitcoin Cash Node: its hints are tested on `test/data/bch-notify`
  (`SequenceData.loadRecordedIn`, `Node/HintsSpec`); what a list of its
  mempool changes on `compareWith` (`Follow/NodeSpec`), with no node.
- Tokens in the mempool, at the tip, in a reorganisation and a fold:
  `TokensSpec`, on `cashRegtest` with `fromChainOf` and `grownToFrom`.

## Measures of the mempool layer

- In memory, with no node: a throwaway built with `-itest` against the
  release library, `RegtestIndex.withRegtestIndex` for the `Layers`, and
  transactions made with haskoin-core's `Tx` and `encode`. The follower
  after its request is `membersOf` then `applyChanges` (exported in a copy).
- A change of `Follow.Node`, which the bench `follow` does not link: diff
  the dumps (`-ddump-simpl -ddump-stg-final -ddump-to-file -dsuppress-uniques`)
  of two release trees, but their date lines; then time 2,000 transactions
  sent to a regtest node, 3 series A B B A: one alone can show 5 % either way.
- The live bytes of a mempool: keep its inputs in an `IORef` up to the
  second reading, or they die before it and the difference is wrong.
- A pure function timed in rounds (the walk of `Layers.Outputs`): GHC shares
  the work between the rounds, which then take no time. Compile the Main with
  `-fno-full-laziness -fno-cse`, and call a NOINLINE function in each round.

## Runs against a node

- The errors of `sendrawtransaction`, run on 29.2.0 and 32.1: `nodeSaid`. −26:
  `reason, details` from Bitcoin Core, `reason (code N)` from Bitcoin Cash Node.
- A regtest node of your own: `-regtest -datadir=SCRATCH -rpcport=A
  -port=B -listen=0 -zmqpubsequence=tcp://127.0.0.1:C`, and the program
  with `--node SCRATCH --node-rpc http://127.0.0.1:A`: it asks the node
  for C. Without `--node` the program runs its own node: `managed.md`.
- `python3 -B -I test/data/sequence/zmtp_record.py HOST PORT sequence
  OUT` records the channel beside the program, counters included. With
  the topic `""` it records every topic of a Bitcoin Cash Node.
- A Bitcoin Cash Node of your own needs `-expire=0`: past its upgrade date
  a release refuses every call but `stop` (−100). Its regtest mines 16 MB
  at most (`-blockmaxsize=32000000`), and expires the mempool once a day
  (`-mempoolexpirytaskperiod=0`: each second, with `setmocktime`). What
  it publishes and its mempool calls: `test/data/bch-notify/README.md`.
- Every stage of the mempool on two regtest nodes of its own:
  `bench/check/mempool_trial.py` (`--net bchreg` or `btcreg`); lists and
  comparisons timed: `mempool_measure.py`. Their heads give the usage.
- Trial ports in 32768-60999 are also those of client sockets: a node
  then logs `Binding RPC on address 127.0.0.1 port N failed`, or a
  client connects to itself (`BadStatusLine`). Start the node again.
- A Bitcoin Cash Node in a trial: `getrawtransaction` of a confirmed
  transaction needs `-txindex=1`, and `listunspent` hides the outputs
  with tokens unless its options say `{"includeTokens": true}`.
- Lost messages in a trial: `SIGSTOP` the indexer while a block of 250
  transactions leaves and joins 150 times (22,000 messages lost none), then
  send a transaction: a loss shows at the next message. Invalidating the
  tip drops the wallet's mempool (lock time = height) with no message.
- `/health` of a new regtest chain fails until a block is mined (a first
  block of 2011). Its `pending` is what is left to read, not the mempool.
  A node under `SIGSTOP` stays healthy for 40 s or more: its RPC hangs.
- The line of another node version, for real: a scratch copy with another
  `checked` release in `Haskoin.Indexer.Networks`, built with `stack
  build`, on a regtest node of your own. A stopped node deletes its cookie:
  the line then says the cookie cannot be read, not that the RPC is down.
- `getrawtransaction TXID 2` has no `prevout` for a transaction of the mempool:
  take the spent amounts from `gettxout`, or from the parent in the mempool.

## The collector on mainnet

- One major collection over mainnet's live data, without the program: a
  throwaway that opens the read-only index through a folder of links to
  its files (the follower writes only `follower/` there, if it does not
  fold), and fills a mempool with `addTx` from settled blocks' answers.
- `compact` of a mempool layer fails ("cannot compact pinned objects"):
  its `Network` holds pinned bytes (`userAgent`, `genesisTx`). Measure on
  `btc` with an empty user agent and a genesis transaction of no script.

## A trial on testnet4

- A fold within the hour: `first-build BLOCKS DIR --network btctest4
  --unsettled 242 --best HASH` (bench), then a second program on DIR with
  `--port 3001`: it folds at its second new block. A first build with
  `--best` at the settled height gives the flat files to `cmp`.
- `bench/check/node_check.py URL --chain testnet4 HEIGHT...` checks the
  running program against the RPC; `answers_check.py` and the benches
  `answers` and `follow` take `--network btctest4` after INDEX.
- `scantxoutset` names an output by a descriptor it infers, such as
  `rawtr(KEY)`: find its address by its script (`validateaddress`).
- `POST /transactions` with curl needs `-H 'Content-Type: text/plain'`:
  a form body is read as parameters (400 "Unknown parameter").
- Most testnet4 blocks hold the coinbase alone; those with transactions
  come every 1 to 2 hours. Wait for a payment in steps under 180 s.
- A failed bind of 127.0.0.1:48332 (`debug.log`) leaves the RPC on `[::1]`
  alone: stop the node on `http://[::1]:48332/`, and start it again.

## haskoin-store beside a regtest node

- Store 2 did not see `invalidateblock` alone: the mempool stages of
  the trial `store-compare` mine two blocks after it.
- Store 3 gives a transaction of the mempool the node's time, as the
  indexer does: their answers are the same bytes (`compare.md`).
