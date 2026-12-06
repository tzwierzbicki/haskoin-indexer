# The ZeroMQ messages of a regtest Bitcoin Cash Node

This folder holds every ZeroMQ message that a real Bitcoin Cash Node
published while a script made each change of the mempool and of the chain
that the indexer follows. It is the Bitcoin Cash twin of `../sequence`,
which comes from Bitcoin Core. Bitcoin Cash Node has no channel `sequence`:
this recording shows what it gives instead, and what it does not give.

The node was **Bitcoin Cash Node v29.2.0** (`/Bitcoin Cash Node:29.2.0/`),
on regtest.

## The files

| File | Content |
|---|---|
| `messages.jsonl` | Each message, one JSON line: the time it came, its topic, its body in hex and its counter. The first line is the time of the subscription |
| `steps.jsonl` | Each step of the script, one JSON line: its time, the ids that it made, the node's answers to `getrawmempool`, `getrawmempool true`, `getmempoolinfo`, `getmempoolentry` and the other RPC calls named, and `calls`: the node, the method and the time of the answer of each RPC call since the step before |
| `record.py` | The script: starts two nodes, records, makes the steps, stops the nodes |

The subscriber is `../sequence/zmtp_record.py`, with the empty topic: it
receives every topic.

## How the data was made

```console
$ cd test/data/bch-notify
$ python3 -B record.py BITCOIND SCRATCH
```

BITCOIND is the `bitcoind` of Bitcoin Cash Node. `record.py` starts two
regtest nodes in the folder SCRATCH, on free ports, with no peer. Both run
with `-expire=0`, which keeps an old release from refusing its RPC.

- Node **A** is the node that the indexer would follow. It has a wallet, and
  publishes the six topics of Bitcoin Cash Node on one address:
  `hashblock`, `hashtx`, `rawblock`, `rawtx`, `hashds` and `rawds`. It runs
  with `-mempoolexpiry=1` (one hour) and `-mempoolexpirytaskperiod=0`, so
  that it looks for expired transactions every second.
- Node **B** makes the blocks that A must receive from elsewhere. It gets
  A's blocks, and A gets its blocks, by `submitblock`, as from a peer.

`record.py` writes `messages.jsonl` and `steps.jsonl` in SCRATCH; these copies
come from one run. The times are those of the run.

The steps, in order:

1. 101 blocks to A's wallet, then the subscription.
2. `t1`, then `c1` and `child`, which spend one another, into A's mempool.
3. A block `b1` that confirms all three.
4. `x` and its child into A's mempool. Then `y`, which spends the coin of
   `x`: A refuses it.
5. B confirms `y` in a block `by`, which A receives.
6. `t3`, and a block `b3` of A that confirms it. Then two blocks `n1` and
   `n2` of B, at the height of `b3` and above, which A receives.
7. `invalidateblock n2`, then `reconsiderblock n2`.
8. `t4`. Then A's clock goes 2 hours ahead (`setmocktime`).

## What the messages show

The body of `hashblock`, `hashtx` and `hashds` is a hash, in the order in
which people write it. The body of `rawblock` and `rawtx` is the block or the
transaction. The body of `rawds` is a transaction too, not a proof.

**Each topic has its own counter.** It is 4 bytes, least significant first,
and it counts the messages that the node published on that topic since it
started, from 0, whether anyone listened or not. So the first message that
a subscriber gets may have a counter above 0: here `hashtx` starts at 102
and `hashblock` at 101. The node had published 102 `hashtx` before: one for
the coinbase of the first block of the chain, which it connects when it
starts, before anyone can subscribe, and one for each of the 101 blocks. It
had published 101 `hashblock`, for blocks 1 to 101, and none for the first
block. A separate run on a new node, subscribed before block 1, saw `hashtx`
1 for the coinbase of block 1 and `hashblock` 0 for block 1. A gap in the
counters of a topic means a lost message.
`hashtx` and `rawtx` are published for the same events, so their counters
are equal here; so are those of `hashblock` and `rawblock`, and of `hashds`
and `rawds`.

The events, with the counters of `hashtx` and `hashblock`:

| Step | Messages |
|---|---|
| `t1` enters the mempool | `hashtx` 102 |
| `c1`, `child` enter | `hashtx` 103, 104 |
| `b1` confirms them | `hashtx` 105 to 108: the coinbase, then `t1`, `child`, `c1` in the order of the block; then `hashblock` 101 |
| `x` and its child enter | `hashtx` 109, 110 |
| `y` is refused | `hashds` 0 and `rawds` 0: the id and the bytes of `x`, the transaction that `y` tried to spend again |
| `by` arrives; `x` and its child leave the mempool | `hashtx` 111, 112: the coinbase of `by`, then `y`; `hashblock` 102. **Nothing** for `x` and its child |
| `t3` enters, `b3` confirms it | `hashtx` 113 (`t3`), then 114, 115 (the coinbase of `b3`, `t3`); `hashblock` 103 |
| `n1` arrives, with as much work as `b3` | **Nothing**: A keeps `b3` |
| `n2` arrives: `n1` and `n2` replace `b3` | `hashtx` 116, 117: the coinbase of `b3` and `t3`, for the block that leaves; 118: `t3` again, as it returns to the mempool; 119, 120: the coinbases of `n1` and `n2`; `hashblock` 104 for `n2` only |
| `invalidateblock n2` | A goes back to `b3`, received before `n1`: `hashtx` 121 (coinbase of `n2`), 122 (`t3`, the mempool accepted again), 123 (coinbase of `n1`), 124, 125 (coinbase of `b3`, `t3`); `hashblock` 105 for `b3` |
| `reconsiderblock n2` | Back to `n2`: `hashtx` 126 to 130, as for the arrival of `n2`; `hashblock` 106 |
| `t4` enters | `hashtx` 131 |
| The clock goes 2 hours ahead: `t3` and `t4` expire | **Nothing** |

What follows from these messages, and from the source of v29.2.0
(`src/zmq/zmqnotificationinterface.cpp`, `src/validation.cpp`,
`src/txmempool.cpp`):

- **No message says that a transaction left the mempool.** The ZeroMQ code
  of the node does not listen to removals. A transaction that a block
  confirms is a `hashtx` of the block; one that a block's conflict removes,
  one that expires and one that the node evicts when its mempool is full
  have no message at all. Eviction was not recorded: it rests on the
  source.
- **`hashtx` is not "new in the mempool".** The node publishes it for a
  transaction that enters the mempool, for each transaction of a block
  that it connects (the coinbase first, then the others in the order of the
  block), and for each transaction of a block that it disconnects.
- **A disconnection announces the whole mempool again.** When the node
  disconnects a block, it takes every transaction of its mempool aside and
  accepts them again (`DisconnectedBlockTransactions::importMempool`). Each
  one is a new `hashtx`, and gets a new entry time: `t3` has time
  1796573126 after the arrival of `n2`, and 1796573127 after
  `reconsiderblock`. So a node with a large mempool sends a `hashtx` for
  each of its transactions at each reorganisation.
- **`hashblock` is for the new best block only.** When the node connects two
  blocks at once, as `n1` and `n2`, only the last has a `hashblock`. A block
  that is stored and not connected, as `n1` at first, has no message. When
  the node only disconnects blocks, the source shows no `hashblock`
  (`UpdatedBlockTip` returns when the new tip is the fork); the recording
  has no such step, because `invalidateblock n2` made `b3` the best block.
- **The messages of a block come before its `hashblock`**, and all of them
  came within 1 millisecond.
- **The messages of a transaction come before the answer of the call that
  sent it; those of a block may come after the answer.** The node publishes
  its messages from a queue. `sendrawtransaction` and the wallet's calls wait
  until the queue has handled the new transaction before they answer
  (`BroadcastTransaction`, `src/node/transaction.cpp`). In the 8 such calls
  here, the `hashtx` of the transaction came 0.02 to 0.28 ms before the
  answer, and so did the `hashds` of `x` before the refusal of `y`. `submitblock`, `generatetoaddress`,
  `invalidateblock` and `reconsiderblock` do not wait: their messages came
  from 0.46 ms before to 0.56 ms after the answer. So a block can be the best
  block by RPC before its `hashblock` comes.

## The mempool by RPC

`steps.jsonl` holds the answers. What they show:

- `getrawmempool` takes one parameter, `verbose`. `getrawmempool false true`
  is refused with error −1 and the help of the call. There is no
  `mempool_sequence`.
- `getrawmempool true` and `getmempoolentry` give, for each transaction,
  `fees` (`base` and `modified`), `size`, `time`, `depends` and `spentby`.
  There is no `vsize`, `weight`, `wtxid`, count or size of ancestors and
  descendants, and no `unbroadcast`.
- `getmempoolinfo` gives `loaded`, `size`, `bytes`, `usage`, `maxmempool`,
  `mempoolminfee`, `minrelaytxfee`, `permitbaremultisig`,
  `maxdatacarriersize` and `total_fee`. None of them counts the changes of
  the mempool: two mempools of the same size, bytes and fees look the same.
- `sendrawtransaction` of a double spend fails with error −26,
  `txn-mempool-conflict (code 18)`. Bitcoin Cash Node has no replacement by
  fee.
- `getmempoolentry` of a transaction that is not in the mempool fails with
  error −5, `Transaction not in mempool`.
- `getzmqnotifications` lists the six topics, each with its address, in the
  order of the type names: `pubhashblock`, `pubhashds`, `pubhashtx`,
  `pubrawblock`, `pubrawds`, `pubrawtx`.
